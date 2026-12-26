# frozen_string_literal: true

require "request_store"

module EzLogsAgent
  # The first view template a request rendered ("app/views/budgets/new.html.erb"),
  # so the HTTP capture can tell a refused save (create rendering "new") from a
  # real one. One ActiveSupport::Notifications subscriber; partials and layouts
  # are separate events and never recorded.
  module RenderedTemplate
    STORE_KEY = :ez_logs_rendered_template
    EVENT = "render_template.action_view"

    def self.install
      return if @installed
      return unless defined?(ActiveSupport::Notifications)

      ActiveSupport::Notifications.subscribe(EVENT) do |*args|
        record(args.last)
      end
      @installed = true
    end

    def self.record(payload)
      identifier = payload.is_a?(Hash) ? payload[:identifier] : nil
      RequestStore.store[STORE_KEY] ||= identifier if identifier
    rescue StandardError
      nil # never disturb rendering
    end

    def self.first
      RequestStore.store[STORE_KEY]
    end

    WROTE_KEY = :ez_logs_wrote_rows

    # Set by the database capturers: this request wrote a row, so a form shown
    # again ("save and add another") is no refused save.
    def self.wrote_rows!
      RequestStore.store[WROTE_KEY] = true
    rescue StandardError
      nil
    end

    def self.wrote_rows?
      RequestStore.store[WROTE_KEY] == true
    end

    INVALID_KEY = :ez_logs_invalid_record
    MAX_REASONS = 3
    MAX_REASON = 200

    # A record whose save was refused by validation in this request (DatabaseCapturer.save_refused): its first
    # messages, the reason a refused save gives ("Last name can't be blank"). Only the first such record;
    # never a message about a sensitive or personal attribute (its text may hold the value typed). Read only
    # when the request was refused (HttpRequest#with_validation_reason).
    def self.invalid!(record)
      store = RequestStore.store
      return if store.key?(INVALID_KEY)

      errors = record.errors
      return if errors.empty?

      names = errors.respond_to?(:attribute_names) ? errors.attribute_names : errors.keys
      table = record.class.respond_to?(:table_name) ? record.class.table_name : nil
      shown = names.reject do |attr|
        attr.to_s == "base" || EzLogsAgent::SensitivePatterns.match?(attr.to_s) || EzLogsAgent::PersonalFields.personal_column?(attr.to_s, table)
      end
      # The app's own sentence first: it says why, the field messages say what to fix.
      base = names.any? { |attr| attr.to_s == "base" } ? base_messages(record, errors) : []
      messages = (base + shown.flat_map { |attr| errors.full_messages_for(attr) }).first(MAX_REASONS)
      store[INVALID_KEY] = messages.join("; ")[0, MAX_REASON] unless messages.empty?
    rescue StandardError
      nil # never disturb validation
    end

    EMAIL_TEXT = /[^\s@]+@[^\s@]+\.[^\s@]+/
    LONG_NUMBER = /\d[\d\s().+-]{4,}\d/
    MIN_QUOTED = 3

    # A :base message is the app's own sentence ("You have no class credits left"), the reason a person was
    # refused, as Next.js sends a form's own message. It may name someone ("Slot taken by Ana Ruiz", from any
    # record or param), so it goes only when it plainly names no one: no email, no long number (a phone), no
    # capital except where a sentence starts (a name), no letter of a script without capitals (a name in 李娜 can't
    # be told apart), and no whole stored value of the record or of a loaded record it has one of. Else never sent.
    def self.base_messages(record, errors)
      return [] unless record.respond_to?(:attributes)

      values = nil
      errors.full_messages_for(:base).select do |message|
        next false unless message.valid_encoding? && names_no_one?(message)

        values ||= quotable_values(record, message.length)
        values.none? { |value| message.match?(/(?<![[:alnum:]])#{Regexp.escape(value).gsub('\\ ', '[[:space:]]+')}(?![[:alnum:]])/i) }
      end
    rescue StandardError
      [] # never lose the field messages over a :base one
    end

    def self.names_no_one?(message)
      return false if message.match?(EMAIL_TEXT) || message.match?(LONG_NUMBER) || message.match?(/\p{Lo}/)

      # A capital (any script's, title case too) is allowed only where a sentence starts: "Dana", "anaRuiz",
      # "by\u00A0Ana" and "late: Dana" are held. A name opening a sentence ("Sorry. Dana booked it") is not seen.
      message.to_enum(:scan, /[\p{Lu}\p{Lt}]/).all? do
        before = Regexp.last_match.pre_match
        before.empty? || before.match?(/[.!?][[:space:]]+\z/)
      end
    end

    def self.quotable_values(record, max_length)
      singular = record.class.respond_to?(:reflect_on_all_associations) ? record.class.reflect_on_all_associations.reject(&:collection?) : []
      loaded = singular.filter_map do |reflection|
        next unless record.association_cached?(reflection.name)

        association = record.association(reflection.name)
        association.target if association.loaded? && association.target.respond_to?(:attributes)
      end
      [record, *loaded].flat_map { |r| people_values(r) }.grep(String)
                       .map { |v| v.dup.force_encoding(Encoding::UTF_8) }
                       .select { |v| v.length <= max_length && v.valid_encoding? }
                       .map { |v| v.strip.squeeze(" ") }.select { |v| v.length >= MIN_QUOTED }.uniq
    end

    # A record's values a sentence could quote about someone: not its declared enums ("pending") nor its STI type
    # ("Booking"), the app's own words.
    def self.people_values(record)
      own_words = record.class.respond_to?(:defined_enums) ? record.class.defined_enums.keys : []
      own_words += [record.class.inheritance_column] if record.class.respond_to?(:inheritance_column)
      record.attributes.except(*own_words).values
    end

    def self.validation_reason
      RequestStore.store[INVALID_KEY]
    end

    # Called at the start of each captured request: never read another request's view.
    def self.reset
      RequestStore.store.delete(STORE_KEY)
      RequestStore.store.delete(WROTE_KEY)
      RequestStore.store.delete(INVALID_KEY)
    rescue StandardError
      nil
    end

    def self.installed?
      @installed == true
    end
  end
end
