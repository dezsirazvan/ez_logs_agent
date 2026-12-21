# frozen_string_literal: true

module EzLogsAgent
  # Single source of truth for the agent's sensitive-key denylist. Used by
  # every capture path that needs to mask a value based on its column /
  # parameter / argument name (Sanitizer for HTTP params + job args,
  # DatabaseCapturer for AR attributes, BulkDatabaseCapturer for SQL
  # WHERE binds + SET values).
  #
  # This is a NAME-pattern denylist — the secondary defense, separate from
  # the primary defense (Rails `encrypts :foo` introspection via
  # `model.class.encrypted_attributes`, handled in EncryptedAttributes).
  # Use both together: the encrypts check catches what the host app
  # declared, this list catches what got past the declaration (legacy
  # columns, manual hashing, externally-generated material).
  #
  # Matching rules:
  # - Case-insensitive
  # - Substring (so `customer_password` matches `password`)
  # - User-extensible via `EzLogsAgent.configuration.excluded_graphql_variable_keys`
  module SensitivePatterns
    # Union of every column / key name we treat as sensitive. Curated
    # from RFC 7468 / OWASP top sensitive-data categories plus
    # ActiveRecord conventions. Keep this list narrow but defensive —
    # adding a pattern is cheap; removing one is a backwards-incompatible
    # behavior change for customer data on the wire.
    PATTERNS = %w[
      password passwd pwd
      token access_token refresh_token api_token auth_token
      secret api_secret client_secret
      api_key apikey private_key privatekey secret_key secretkey
      public_key signing_key
      credential auth authorization
      encrypted encrypted_data
      pem cipher nonce salt digest signature hmac
      ssn social_security
      credit_card card_number cvv cvc
      passcode cardnumber
      verification_code recovery_code backup_code one_time_code login_code
      jwt webhook_url connection_string database_url access_key auth_key session_key license_key
      encryption_key ssh_key master_key mnemonic seed_phrase auth_code reset_code invite_code magic_link
    ].freeze

    # Short secret names matched only as a WHOLE word of the key (split on non-letters and
    # camelCase), so `pin` matches `pin`, `pinCode`, `mdm_unlock_pin` but never `shipping`.
    # Same list as the Next.js agent's SENSITIVE_WORD_PATTERNS.
    WORD_PATTERNS = %w[pin otp totp iban mfa passphrase jti dsn].freeze

    # A table of one-time codes and links: by a word of its name ("verification", "email_verifications",
    # "otp_codes", "magic_links"), or a table of codes named for signing in ("login_codes", "sms_codes",
    # "two_factor_codes"). Its code column is a secret whatever it is called: Better Auth's "verification"
    # keeps the emailed code in "value" and a reset, magic-link or one-time token in "identifier". Same rule
    # and word split as ezlogs-nextjs (isOneTimeCodeColumn), the trigger SQL and the server
    # (SensitiveFieldRedactor).
    ONE_TIME_CODE_TABLE_WORDS = %w[verification verifications otp otps passcode passcodes magic].freeze
    SIGN_IN_CODE_TABLE_WORDS = %w[login signin sign sms auth email phone mfa factor time verify].freeze
    ONE_TIME_CODE_COLUMNS = %w[value code identifier].freeze

    module_function

    # A column of a table (its table name, its model name, or both): secret by its name, or the code column
    # of a table of one-time codes.
    def column?(key, *tables)
      match?(key) || one_time_code_column?(key, *tables)
    end

    def one_time_code_column?(key, *tables)
      return false if key.nil?
      return false unless tables.any? { |table| one_time_code_table?(table) }

      ONE_TIME_CODE_COLUMNS.include?(words(key).last)
    end

    def one_time_code_table?(table)
      w = words(table)
      w.intersect?(ONE_TIME_CODE_TABLE_WORDS) ||
        (%w[code codes].include?(w.last) && w.intersect?(SIGN_IN_CODE_TABLE_WORDS))
    end

    # Words of a name: acronyms, then camelCase, split ("OTPCode" is otp + code), as the other agents split.
    def words(name)
      name.to_s.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2').gsub(/([a-z0-9])([A-Z])/, '\1_\2').downcase.split(/[^a-z0-9]+/).reject(&:empty?)
    end

    # @param key [String, Symbol, nil]
    # @return [Boolean] true if the key matches a sensitive pattern OR
    #   matches a user-configured pattern in `excluded_graphql_variable_keys`
    def match?(key)
      return false if key.nil?

      # A pure function of the key and the configured patterns, asked for every key of every
      # event: remembered per key (bounded), forgotten when the configured patterns change.
      # An error is never remembered (it answers true, fail closed).
      users = user_patterns_cache
      users_id = users.object_id
      memo = @memo
      if @memo_users_id != users_id || memo.size >= MEMO_MAX
        memo = @memo = {}
        @memo_users_id = users_id
      end
      text = key.to_s
      known = memo[text]
      return known unless known.nil?

      result = computed_match?(text, users)
      # Only into the memo of the patterns it was computed with (a reconfiguration meanwhile
      # starts a new one), and never a long key (a JSON body's or a column's own text).
      memo[text.frozen? ? text : text.dup.freeze] = result if text.length <= MEMO_KEY_MAX && @memo_users_id == users_id
      result
    rescue StandardError
      # Defensive: if configuration access raises, treat as sensitive.
      # Better to over-mask than to leak.
      true
    end

    MEMO_MAX = 4_096
    MEMO_KEY_MAX = 256
    @memo = {}
    @memo_users_id = nil

    def computed_match?(key, user_patterns)
      key_lower = key.to_s.downcase
      words = key.to_s.gsub(/([a-z0-9])([A-Z])/, '\1_\2').downcase.split(/[^a-z0-9]+/)
      return true if WORD_PATTERNS.intersect?(words)

      # Substring patterns, on the key as written and on its words joined with "_" (so `apiKey`
      # and `api-key` match `api_key` too): only ever more matches than the key alone.
      joined = words.join("_")
      return true if PATTERNS.any? { |pattern| key_lower.include?(pattern) || joined.include?(pattern) }

      (user_patterns || []).any? { |pattern| key_lower.include?(pattern) || joined.include?(pattern) }
    end
    private_class_method :computed_match?

    # Memoized lookup of user-configured patterns, already lowercased.
    # Called per HTTP param, per DB attribute, per job arg key. Without
    # the cache it would dispatch into EzLogsAgent.configuration on
    # every check.
    #
    # The cache is keyed by `object_id` of the configured array, so
    # `EzLogsAgent.configure { |c| c.excluded_graphql_variable_keys = [...] }`
    # invalidates it naturally (assigning a new array changes its id).
    # No explicit invalidation needed.
    def user_patterns_cache
      configured = EzLogsAgent.configuration.excluded_graphql_variable_keys
      return @cached_user_patterns if configured.nil? && @cached_source_id.nil?

      source_id = configured&.object_id
      if source_id != @cached_source_id
        @cached_user_patterns =
          (configured || []).map { |p| p.to_s.downcase }.freeze
        @cached_source_id = source_id
      end
      @cached_user_patterns
    end
    private_class_method :user_patterns_cache
  end
end
