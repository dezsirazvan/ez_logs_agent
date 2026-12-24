# frozen_string_literal: true

module EzLogsAgent
  module Capturers
    # Captures database operations via ActiveRecord model lifecycle callbacks.
    #
    # This capturer:
    # - Installs after_create, after_update, after_destroy callbacks on ActiveRecord::Base
    # - Captures model class, record id, and operation type
    # - Extracts resource_ids from the model instance
    # - For updates, extracts curated business-relevant change context
    # - Preserves correlation_id from current context
    # - Never crashes the host application (fail-open)
    # - Respects capture_database configuration flag
    #
    # == What This Capturer Does NOT Do
    #
    # - Parse SQL queries
    # - Dump full attribute diffs
    # - Include sensitive data
    # - Guess actors
    # - Act as an audit log
    #
    # == Event Shape
    #
    # Produces events with:
    # - source_type: :database_callback
    # - source_data: { model_class: "User", operation: "create|update|destroy" }
    # - outcome: :success
    # - correlation_id: EzLogsAgent::Correlation.current (if present)
    # - resource_ids: [{ resource_type: "User", resource_id: "123" }]
    # - context: { changes: [{ attribute: "status", from: "pending", to: "shipped" }, ...] } (updates only, if meaningful)
    #
    class DatabaseCapturer
      # Attributes to always ignore when detecting business changes
      IGNORED_ATTRIBUTES = %w[
        id
        created_at
        updated_at
        lock_version
        encrypted_password
        reset_password_token
        reset_password_sent_at
        remember_created_at
        confirmation_token
        confirmed_at
        confirmation_sent_at
        unconfirmed_email
        unlock_token
        locked_at
        sign_in_count
        current_sign_in_at
        last_sign_in_at
        current_sign_in_ip
        last_sign_in_ip
      ].freeze

      # A stored password hash (Devise encrypted_password, has_secure_password's *password_digest, ...).
      # Same rule as ezlogs-nextjs (db/shared.ts), camelCase included.
      PASSWORD_HASH_COLUMN = /\A(?:encrypted_?password|(?:\w+_)?password_?digest|(?:hashed|crypted)_?password|password_?(?:hash|crypted))\z/i
      # A password change is only a fact, as the Supabase install's pw_changed: never the hash.
      PASSWORD_CHANGE = ["password", %w[[FILTERED] [FILTERED]]].freeze

      # Foreign key changes are now captured because they represent meaningful
      # relationship changes (e.g., profile_id, user_id).
      # Previously we filtered them out, but this loses important context.
      # FOREIGN_KEY_PATTERN = /_id\z/  # Removed January 2026

      # Sensitive-attribute name pattern denylist (secondary defense after
      # `encrypts :foo` introspection) lives in EzLogsAgent::SensitivePatterns —
      # see sensitive_attribute? below.

      @installed = false
      @callbacks_registered = false

      class << self
        # Installs ActiveRecord lifecycle callbacks for database capture.
        #
        # This method is idempotent and can be called multiple times safely.
        # Only installs if ActiveRecord is present.
        #
        # @return [void]
        def install
          return unless defined?(ActiveRecord::Base)
          return if @installed

          # Memoize config values that the per-row hot path reads on
          # every callback. Without this, each captured create / update
          # / destroy pays a method dispatch into the configuration
          # object (`EzLogsAgent.configuration.capture_database`) plus
          # an `all_excluded_tables.include?` Hash dispatch. On a request
          # that touches dozens of rows the overhead is real.
          # Runtime mutations require uninstall! + install to take effect
          # (acceptable — nobody flips capture_database at runtime).
          @capture_enabled =
            begin
              EzLogsAgent.configuration.capture_database
            rescue StandardError
              false
            end
          @excluded_tables =
            begin
              EzLogsAgent.configuration.all_excluded_tables.dup.freeze
            rescue StandardError
              [].freeze
            end
          @display_name_for =
            begin
              (EzLogsAgent.configuration.display_name_for || {}).dup.freeze
            rescue StandardError
              {}.freeze
            end

          # Only register callbacks once per Ruby process
          unless @callbacks_registered
            ActiveRecord::Base.class_eval do
              after_create { |model| EzLogsAgent::Capturers::DatabaseCapturer.handle_create(model) }
              after_update { |model| EzLogsAgent::Capturers::DatabaseCapturer.handle_update(model) }
              after_destroy { |model| EzLogsAgent::Capturers::DatabaseCapturer.handle_destroy(model) }
            end
            ActiveRecord::Base.prepend(SkippedCallbacks)
            @callbacks_registered = true
          end

          @installed = true
          EzLogsAgent::Logger.debug("[DatabaseCapturer] Installed")
        rescue StandardError => e
          EzLogsAgent::Logger.error("[DatabaseCapturer] Installation failed: #{e.class}")
        end

        # A save of a captured model refused by its validation: its messages kept for the request (never an excluded
        # table's). Never raises.
        def save_refused(model)
          return unless @capture_enabled
          return if model.errors.empty? || EzLogsAgent::Configuration.excluded_model?(model.class, @excluded_tables || [])

          EzLogsAgent::RenderedTemplate.invalid!(model)
        rescue StandardError
          nil
        end

        # Handles after_create callback
        #
        # @param model [ActiveRecord::Base] The created model instance
        # @return [void]
        def handle_create(model)
          return unless capture_enabled?

          note_session_sign_in(model) # a sessions table is excluded, its sign-in still counts
          return ::EzLogsAgent::RenderedTemplate.wrote_rows! if table_excluded?(model) # never read an excluded row

          ::EzLogsAgent::IgnoredFields.compare(model)
          context = extract_initial_attributes(model) || {}
          context[:display_name] = resolve_display_name(model)
          capture_event(model, "create", context: context.presence)
        rescue StandardError => e
          EzLogsAgent::Logger.error("[DatabaseCapturer] handle_create failed: #{e.class}")
        end

        # Handles after_update callback
        #
        # @param model [ActiveRecord::Base] The updated model instance
        # @return [void]
        def handle_update(model)
          return unless capture_enabled?

          ::EzLogsAgent::IgnoredFields.compare(model) unless table_excluded?(model) # changed or not: a dropped field
          # A save that changed nothing ran no UPDATE (Rails skips it) but still runs after_update: nothing happened,
          # so nothing is sent (a page that saves its settings unchanged on every load is no "Updated profile").
          return if model.respond_to?(:saved_changes) && model.saved_changes.empty?
          return ::EzLogsAgent::RenderedTemplate.wrote_rows! if table_excluded?(model) # never read an excluded row

          context = extract_change_context(model) || {}
          context[:display_name] = resolve_display_name(model)
          capture_event(model, "update", context: context.presence)
        rescue StandardError => e
          EzLogsAgent::Logger.error("[DatabaseCapturer] handle_update failed: #{e.class}")
        end

        # Handles after_destroy callback
        #
        # @param model [ActiveRecord::Base] The destroyed model instance
        # @return [void]
        def handle_destroy(model)
          return unless capture_enabled?
          return ::EzLogsAgent::RenderedTemplate.wrote_rows! if table_excluded?(model) # never read an excluded row

          context = { display_name: resolve_display_name(model) }
          capture_event(model, "destroy", context: context.presence)
        rescue StandardError => e
          EzLogsAgent::Logger.error("[DatabaseCapturer] handle_destroy failed: #{e.class}")
        end

        # update_columns / update_column: no callbacks run, so the change is built from the values
        # before and after. Sent when the transaction commits (Rails 7.2+), else at once.
        def handle_columns_update(model, before)
          return unless capture_enabled?

          changes = before.each_with_object({}) do |(attribute, from), acc|
            to = model[attribute]
            acc[attribute] = [from, to] unless from == to
          end
          meaningful = filter_meaningful_changes(changes, model)
          return if meaningful.empty?

          context = build_change_context(meaningful, model)
          context[:display_name] = resolve_display_name(model)
          capture_outside_callbacks(model, "update", context.compact)
        rescue StandardError => e
          EzLogsAgent::Logger.error("[DatabaseCapturer] handle_columns_update failed: #{e.class}")
        end

        # record.delete: no callbacks run.
        # A write that skipped callbacks still wrote a row (refused_redirect reads this). Never raises.
        def note_write
          ::EzLogsAgent::RenderedTemplate.wrote_rows!
        rescue StandardError
          nil
        end

        def handle_delete(model)
          return unless capture_enabled?

          capture_outside_callbacks(model, "destroy", { display_name: resolve_display_name(model) }.compact)
        rescue StandardError => e
          EzLogsAgent::Logger.error("[DatabaseCapturer] handle_delete failed: #{e.class}")
        end

        private

        def capture_outside_callbacks(model, operation, context)
          return if table_excluded?(model)

          event = EzLogsAgent::EventBuilder.build(
            source_type: :database_callback,
            source_data: { model_class: model.class.name, operation: operation },
            outcome: :success,
            correlation_id: EzLogsAgent::Command.correlation,
            resource_ids: extract_resource_ids(model),
            context: EzLogsAgent::Command.with_actor(context.presence),
            duration_ms: nil
          )
          EzLogsAgent::Transactional.push_for(model.class, event)
        end

        # Checks if database capture is enabled. Reads the memoized
        # value set at install time (no config-object dispatch on the
        # hot path).
        #
        # @return [Boolean]
        def capture_enabled?
          @capture_enabled
        end

        # A new row of the (excluded) sessions table that belongs to someone: an app's own sign-in (Rails 8's
        # authentication generator, any session-per-row login) signed someone in during this request. Only
        # that fact is sent (the request's signed_in, as for Devise); the row stays out: it holds the session's
        # token, IP and browser. "Belongs to someone": a user_id set (as before), or a belongs_to of the model,
        # set, to a person whatever it is called (an identity): a model with an email column, as the person a
        # sign-in names has. A guest's session (its tenant or device set, its person unset) is no one's when
        # that tenant or device has no email column, nor is a session store row (session_id, data).
        PERSON_EMAIL_COLUMNS = %w[email email_address].freeze
        SESSION_TABLES = %w[sessions session].freeze

        def note_session_sign_in(model)
          table = model.class.respond_to?(:table_name) ? model.class.table_name.to_s.split(".").last.to_s.delete('"') : nil
          return unless SESSION_TABLES.include?(table) && table_excluded?(model)
          return unless session_owned?(model)

          EzLogsAgent::Middleware::HttpRequest.note_signed_in
        rescue StandardError
          nil
        end

        def session_owned?(model)
          return true if model.has_attribute?(:user_id) && !model[:user_id].nil?

          model.class.reflect_on_all_associations(:belongs_to).any? do |owner|
            next false if owner.polymorphic?

            keys = Array(owner.foreign_key).map(&:to_s)
            keys.all? { |key| model.has_attribute?(key) && !model[key].nil? } && person_model?(owner)
          end
        end

        def person_model?(owner)
          klass = owner.klass # a missing owner class is no person; the next belongs_to is still read
          klass.respond_to?(:column_names) && (klass.column_names & PERSON_EMAIL_COLUMNS).any?
        rescue StandardError
          false
        end

        # Checks if the model's table is in the excluded_tables list.
        # Reads the memoized list set at install time.
        #
        # @param model [ActiveRecord::Base] The model instance
        # @return [Boolean]
        def table_excluded?(model)
          return false unless model.class.respond_to?(:table_name)

          EzLogsAgent::Configuration.excluded_model?(model.class, @excluded_tables)
        rescue StandardError
          false
        end

        # Captures a database event and pushes to buffer
        #
        # @param model [ActiveRecord::Base] The model instance
        # @param operation [String] The operation type ("create", "update", "destroy")
        # @param context [Hash, nil] Optional context with change information
        # @return [void]
        def capture_event(model, operation, context: nil)
          ::EzLogsAgent::RenderedTemplate.wrote_rows! # a row was written, captured or not
          return if table_excluded?(model)

          event = EzLogsAgent::EventBuilder.build(
            source_type: :database_callback,
            source_data: {
              model_class: model.class.name,
              operation: operation
            },
            outcome: :success,
            correlation_id: EzLogsAgent::Command.correlation,
            resource_ids: extract_resource_ids(model),
            context: EzLogsAgent::Command.with_actor(context),
            duration_ms: nil
          )

          EzLogsAgent::Transactional.push_for(model.class, event)
        rescue StandardError => e
          EzLogsAgent::Logger.error("[DatabaseCapturer] capture_event failed: #{e.class}")
        end

        # Extracts resource_ids from model
        #
        # @param model [ActiveRecord::Base] The model instance
        # @return [Array<Hash>] Array with single resource identifier
        def extract_resource_ids(model)
          [
            {
              resource_type: model.class.name,
              resource_id: EzLogsAgent::Tenant.qualified_id(model)
            }
          ]
        rescue StandardError
          []
        end

        # Resolves a human-readable display name for a model instance
        #
        # Uses configuration if provided, otherwise falls back to common patterns:
        # 1. Custom field from config.display_name_for[ModelClass]
        # 2. name, title, number, label, then <model>_number (if it responds), the first present
        #
        # Returns nil if no meaningful name found. The frontend can decide
        # to show the resource ID as a fallback if needed.
        #
        # IMPORTANT: This method only reads attributes already loaded in memory.
        # It does NOT trigger any database queries.
        # Configured fields should be direct attributes, not associations.
        #
        # @param model [ActiveRecord::Base] The model instance
        # @return [String, nil] The display name, or nil if no meaningful name found
        def singular_name(model)
          klass = model.class
          klass.respond_to?(:model_name) ? klass.model_name.singular : klass.name.to_s.underscore.tr("/", "_")
        end

        METHOD_NAMES_PER_ACTION = 50

        # True for the first METHOD_NAMES_PER_ACTION rows named in the current action (per thread);
        # outside any action, per second.
        def method_names_allowed?
          key = EzLogsAgent::Correlation.current || "none:#{Process.clock_gettime(Process::CLOCK_MONOTONIC).to_i}"
          state = Thread.current[:ezlogs_method_names]
          state = Thread.current[:ezlogs_method_names] = [key, 0] if state.nil? || state[0] != key
          state[1] += 1
          state[1] <= METHOD_NAMES_PER_ACTION
        rescue StandardError
          false
        end

        def resolve_display_name(model)
          # A row of a list of phones or addresses would be named by the number or the street.
          return nil if personal_table_name(model)

          # Check for configured custom field (memoized list, see install).
          custom_field = @display_name_for[model.class.name]

          # A name shows on shared links and in MCP: never read one from a secret-named or personal
          # attribute (a phone, an address).
          if custom_field && !EzLogsAgent::SensitivePatterns.match?(custom_field) &&
             !EzLogsAgent::PersonalFields.personal_key?(custom_field) && model.respond_to?(custom_field)
            value = model.public_send(custom_field)
            return value.to_s if value.present?
          end

          # Fallback chain, the same as ezlogs-nextjs and the Supabase install:
          # name → title → number → label → <model>_number (Billing::Invoice: "billing_invoice_number",
          # as its table billing_invoices reads on the server), never a secret-named one ("card_number").
          # A column is read as stored; an app method of that name (a `name` built from first and last
          # name) is called only for the first METHOD_NAMES_PER_ACTION rows of an action: a backfill of a
          # million rows never runs the app's code (and its queries) once per row.
          # Every stored column of the chain before any method: a stored number ("R1003") names an order better than an
          # app's `name` method built from its customer ("Ben Okafor"), and it is what ezlogs-nextjs and the Supabase
          # install read (columns only), so the same row has the same name on every stack.
          attrs = [:name, :title, :number, :label, :"#{singular_name(model)}_number"].reject do |attr|
            EzLogsAgent::SensitivePatterns.match?(attr) || EzLogsAgent::PersonalFields.personal_key?(attr)
          end
          if model.respond_to?(:has_attribute?)
            attrs.each do |attr|
              value = model.read_attribute(attr) if model.has_attribute?(attr)
              return value.to_s if value.present?
            end
          end
          if method_names_allowed?
            attrs.each do |attr|
              next if model.respond_to?(:has_attribute?) && model.has_attribute?(attr)

              value = model.public_send(attr) if model.respond_to?(attr)
              return value.to_s if value.present?
            end
          end

          # No meaningful name found - return nil
          # Frontend can show resource ID as fallback if needed
          nil
        rescue StandardError => e
          EzLogsAgent::Logger.error("[DatabaseCapturer] resolve_display_name failed: #{e.class}")
          nil
        end

        # Extracts curated business change context from model's saved_changes
        #
        # Rules:
        # - Only for updates
        # - Pick meaningful attributes (ignore technical fields)
        # - Ignore foreign keys
        # - Ignore sensitive data
        # - Only scalar values (String, Integer, Float, Boolean, Symbol, NilClass)
        # - Value must have actually changed (from != to, not both nil)
        #
        # @param model [ActiveRecord::Base] The updated model instance
        # @return [Hash, nil] Context hash with change, or nil if no meaningful change
        def extract_change_context(model)
          return nil unless model.respond_to?(:saved_changes)

          changes = model.saved_changes
          return nil if changes.nil? || changes.empty?

          # Find meaningful changes (excludes encrypted columns + sensitive
          # name patterns — see meaningful_attribute? / encrypted_attribute?)
          meaningful_changes = filter_meaningful_changes(changes, model)
          meaningful_changes << PASSWORD_CHANGE if password_changed?(changes)
          return nil if meaningful_changes.empty?

          # Build context with all meaningful changes
          build_change_context(meaningful_changes, model)
        rescue StandardError => e
          EzLogsAgent::Logger.error("[DatabaseCapturer] extract_change_context failed: #{e.class}")
          nil
        end

        # Extracts initial attributes from a newly created model
        #
        # Uses the same filtering rules as update changes:
        # - Only meaningful attributes (not technical/ignored)
        # - Only scalar values
        # - Skip nil values (no point recording "attribute: nil")
        # - Skip foreign keys and sensitive data
        #
        # @param model [ActiveRecord::Base] The created model instance
        # @return [Hash, nil] Context hash with initial_attributes, or nil if none
        def extract_initial_attributes(model)
          return nil unless model.respond_to?(:attributes)

          attributes = model.attributes
          return nil if attributes.nil? || attributes.empty?

          # Filter to meaningful, non-nil scalar attributes
          meaningful_attrs = attributes.select do |attribute, value|
            meaningful_attribute?(attribute, model) &&
              scalar?(value) &&
              !value.nil?
          end

          return nil if meaningful_attrs.empty?

          # Format values for JSON; a personal field's value never leaves the app (PersonalFields)
          table = personal_table_name(model)
          formatted_attrs = meaningful_attrs.to_h do |attribute, v|
            [attribute, EzLogsAgent::PersonalFields.personal_column?(attribute, table) ? EzLogsAgent::PersonalFields.mask_value(v) : EzLogsAgent::PersonalFields.mask_nested(format_value_for_json(v))]
          end

          { initial_attributes: formatted_attrs }
        rescue StandardError => e
          EzLogsAgent::Logger.error("[DatabaseCapturer] extract_initial_attributes failed: #{e.class}")
          nil
        end

        # Filters changes to only meaningful business attributes
        #
        # @param changes [Hash] The saved_changes hash
        # @param model [ActiveRecord::Base] The model instance (used to
        #   consult `record.class.encrypted_attributes` so columns declared
        #   `encrypts :foo` are never captured, regardless of their name).
        # @return [Array<Array>] Array of [attribute, [from, to]] pairs
        def filter_meaningful_changes(changes, model)
          changes.select do |attribute, (from, to)|
            meaningful_attribute?(attribute, model) &&
              scalar_values?(from, to) &&
              values_actually_changed?(from, to)
          end.to_a
        end

        def password_changed?(changes)
          changes.any? { |attribute, (from, to)| attribute.to_s.match?(PASSWORD_HASH_COLUMN) && from != to }
        end

        # Checks if an attribute is meaningful (not technical/ignored).
        #
        # @param attribute [String] The attribute name
        # @param model [ActiveRecord::Base, nil] The model instance — when
        #   supplied, columns declared `encrypts :foo` on the model class
        #   are dropped regardless of name. Authoritative drop: if the host
        #   app encrypted the column, we never capture it.
        # @return [Boolean]
        def meaningful_attribute?(attribute, model = nil)
          attr_str = attribute.to_s

          # Skip explicitly ignored attributes
          return false if IGNORED_ATTRIBUTES.include?(attr_str)
          # The model's own Rails timestamps: created_on / updated_on are Rails stamps too (Redmine's).
          return false if model && model.class.respond_to?(:all_timestamp_attributes_in_model) &&
                          model.class.all_timestamp_attributes_in_model.include?(attr_str)

          # Foreign keys (_id) are now captured because they represent meaningful
          # relationship changes (e.g., assigned_to_id changing from user A to user B)
          # Previously filtered via FOREIGN_KEY_PATTERN - removed January 2026

          # Authoritative: drop anything the host app declared `encrypts` on.
          # Rails decrypts at the attribute layer before saved_changes fires,
          # so without this check the plaintext would land on the wire.
          return false if model && encrypted_attribute?(attr_str, model)

          # Skip name-pattern-sensitive data (legacy / non-encrypts paths).
          return false if sensitive_attribute?(attr_str)
          # The code column of a table of one-time codes ("otp_codes.code"), whatever it is called.
          return false if model && EzLogsAgent::SensitivePatterns.one_time_code_column?(attr_str, model.class.table_name, model.class.name)

          true
        end

        # Checks whether the host app declared `encrypts :<attribute>` on
        # this model's class. Delegates to EncryptedAttributes (single
        # source of truth shared with BulkDatabaseCapturer, which only has
        # the class — no instance — for bulk operations).
        #
        # @param attribute [String] The attribute name (already to_s'd)
        # @param model [ActiveRecord::Base] The model instance
        # @return [Boolean]
        def encrypted_attribute?(attribute, model)
          EzLogsAgent::EncryptedAttributes.attribute?(model.class, attribute)
        end

        # Checks if attribute name contains sensitive patterns.
        # Delegates to SensitivePatterns (single source of truth shared
        # with Sanitizer and BulkDatabaseCapturer).
        #
        # @param attribute [String] The attribute name
        # @return [Boolean]
        def sensitive_attribute?(attribute)
          EzLogsAgent::SensitivePatterns.match?(attribute)
        end

        # Checks if both values are scalar types
        #
        # @param from [Object] The old value
        # @param to [Object] The new value
        # @return [Boolean]
        def scalar_values?(from, to)
          scalar?(from) && scalar?(to)
        end

        # Checks if a value is a scalar type (simple, serializable values)
        #
        # Includes Date/Time types which are meaningful business values
        # (e.g., discarded_at for soft deletes, published_at, expires_at)
        #
        # Includes BigDecimal which Rails uses for decimal columns
        # (e.g., prices, percentages, rates)
        #
        # Includes arrays of scalar values (e.g., PostgreSQL array columns
        # like email lists)
        #
        # @param value [Object] The value to check
        # @return [Boolean]
        def scalar?(value)
          return true if value.nil? ||
            value.is_a?(String) ||
            value.is_a?(Integer) ||
            value.is_a?(Float) ||
            value.is_a?(BigDecimal) ||
            value.is_a?(TrueClass) ||
            value.is_a?(FalseClass) ||
            value.is_a?(Symbol) ||
            value.is_a?(Date) ||
            value.is_a?(Time)
          # Note: DateTime inherits from Date, so Date check covers it

          # Arrays of scalars are also allowed (e.g., email arrays)
          return value.all? { |v| scalar?(v) } if value.is_a?(Array)

          false
        end

        # Checks if values actually changed (not both nil)
        #
        # @param from [Object] The old value
        # @param to [Object] The new value
        # @return [Boolean]
        def values_actually_changed?(from, to)
          # Both nil means no real change
          return false if from.nil? && to.nil?

          # Values must be different
          from != to
        end

        # Builds context hash with all meaningful changes
        #
        # Captures ALL meaningful changes for better visibility:
        # - Shows what actually changed in the UI
        # - Enables better event descriptions
        # - Still excludes sensitive/technical fields
        # - Formats Date/Time values as ISO strings for JSON serialization
        #
        # @param meaningful_changes [Array<Array>] Array of [attribute, [from, to]] pairs
        # @return [Hash] Context hash with changes array
        def build_change_context(meaningful_changes, model = nil)
          table = personal_table_name(model)
          changes = meaningful_changes.map do |attribute, (from, to)|
            # A personal field: the change, never the values (only changed values reach here).
            if EzLogsAgent::PersonalFields.personal_column?(attribute, table)
              next { attribute: attribute.to_s, from: EzLogsAgent::PersonalFields.mask_value(from), to: EzLogsAgent::PersonalFields.mask_value(to) }
            end

            {
              attribute: attribute.to_s,
              from: EzLogsAgent::PersonalFields.mask_nested(format_value_for_json(from)),
              to: EzLogsAgent::PersonalFields.mask_nested(format_value_for_json(to))
            }
          end

          { changes: changes }
        end

        # The model's name when it is a list of phones, addresses or IPs ("PhoneNumber"): its value
        # columns are personal. Nil otherwise.
        def personal_table_name(model)
          return nil unless model

          names = [model.class.name, (model.class.table_name if model.class.respond_to?(:table_name))]
          names.find { |name| EzLogsAgent::PersonalFields.personal_table?(name) }
        rescue StandardError
          nil
        end

        # Formats a value for JSON serialization
        #
        # Date/Time values are converted to ISO 8601 strings
        # BigDecimal values are converted to floats (JSON doesn't support BigDecimal)
        # Arrays are recursively formatted
        # Other values pass through unchanged
        #
        # @param value [Object] The value to format
        # @return [Object] The formatted value
        def format_value_for_json(value)
          case value
          when Time, DateTime
            # Its fraction too, as the database keeps it: two saves in one second are two times, never "no change".
            value.iso8601(value.respond_to?(:usec) && value.usec.positive? ? 6 : 0)
          when Date
            value.to_s
          when BigDecimal
            value.to_f
          when Array
            value.map { |v| format_value_for_json(v) }
          else
            value
          end
        end
      end
    end
  end
end

module EzLogsAgent
  module Capturers
    # The writes that skip Active Record callbacks: update_columns (and update_column, which calls
    # it) and delete. Recorded after they succeed; never changes what they do or return.
    module SkippedCallbacks
      def update_columns(attributes)
        before = {}
        begin
          attributes.each_key do |name|
            column = name.to_s
            column = self.class.attribute_aliases[column] || column
            before[column] = self[column] if has_attribute?(column)
          end
        rescue StandardError
          before = {}
        end
        result = super
        DatabaseCapturer.note_write if result
        DatabaseCapturer.handle_columns_update(self, before) if result && before.any?
        result
      end

      # A save refused by validation (`save` returned false): its messages, the reason a refused form gives
      # (RenderedTemplate). Only a save that was tried: a `valid?` check alone (a preview, a dry run) refuses nothing.
      def save(*args, **options, &block)
        result = super
        DatabaseCapturer.save_refused(self) if result == false
        result
      end

      # `save!` (and `create!`, `update!`) never calls `save`: its refusal is the RecordInvalid it raises, unchanged.
      def save!(*args, **options, &block)
        super
      rescue ::ActiveRecord::RecordInvalid => e
        DatabaseCapturer.save_refused(self) if e.record.equal?(self)
        raise
      end

      def delete
        was_persisted = persisted?
        result = super
        DatabaseCapturer.note_write if was_persisted && destroyed?
        DatabaseCapturer.handle_delete(self) if was_persisted && destroyed?
        result
      end
    end
  end
end
