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
      # A :base message is the app's own sentence, free to quote what was typed ("ana@… is already invited"): never sent.
      shown = names.reject do |attr|
        attr.to_s == "base" || EzLogsAgent::SensitivePatterns.match?(attr.to_s) || EzLogsAgent::PersonalFields.personal_column?(attr.to_s, table)
      end
      messages = shown.flat_map { |attr| errors.full_messages_for(attr) }.first(MAX_REASONS)
      store[INVALID_KEY] = messages.join("; ")[0, MAX_REASON] unless messages.empty?
    rescue StandardError
      nil # never disturb validation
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
