# frozen_string_literal: true

require "request_store"
require "set"

module EzLogsAgent
  # The fields a write request sent that the app's own strong parameters left out, never read, and that the
  # record it saved does not hold: a form whose field the app no longer accepts ("notes" dropped from `permit`
  # in a deploy) saves without it, answers success, and the person's input is gone.
  #
  # A name is reported only when a record saved in the request has that column as text (string or text: what a
  # person types) and its stored value, after the save, matches none of the values sent for that name: a field
  # sent back unchanged (a prefilled read-only email, a JSON client sending the whole object, one row of a
  # `fields_for` list) lost nothing and is never named. Numbers, dates, booleans and every other type are never
  # named: a value sent back in another format ("$1,234.50", a time without its microseconds, an unchecked
  # box's "0" against NULL) cannot be told from a lost edit.
  # A field any permit of the request kept, or the app read itself (`params[:order][:coupon]`, `fetch`, `dig`,
  # `key?`, `delete`, `slice`, ...), is never named; a request where the app takes or walks everything
  # (`permit!`, `to_unsafe_h`, `each_pair`, ...) reports nothing. Fields read from `request.params` or the raw
  # body cannot be seen: such an app's form fields are never named unless its record shows them lost.
  #
  # Read-only: `permit` / `expect` run exactly as before and return the same object. Sent values stay in the
  # request's memory to compare and are never sent; only names leave. The request's root params (controller,
  # action, the model's hash) are never read here: only a hash the app itself permitted from.
  module IgnoredFields
    ACTIVE_KEY = :ez_logs_ignored_fields_active
    STORE_KEY = :ez_logs_permits
    DEPTH_KEY = :ez_logs_permit_depth
    MAX_FIELDS = 10
    NAME = /\A[a-z_][a-z0-9_]{0,63}\z/
    # Rails and form plumbing, never a field of the record; stamps the app sets itself.
    PLUMBING = %w[id _destroy _method authenticity_token utf8 commit button format locale
                  created_at updated_at lock_version].freeze

    # Rails 8 routes `permit` and `expect` (and their nested hashes) through `permit_filters`; older Rails
    # through `permit` itself. One of the two is wrapped, never both, so a hash is noted once.
    module PermitFilters
      protected

      def permit_filters(*args, **opts)
        EzLogsAgent::IgnoredFields.inside { super.tap { |result| EzLogsAgent::IgnoredFields.note(self, result) } }
      end
    end

    module Permit
      def permit(*filters)
        EzLogsAgent::IgnoredFields.inside { super.tap { |result| EzLogsAgent::IgnoredFields.note(self, result) } }
      end
    end

    # The app reading a field itself: that field is used, whatever permit said.
    module Reads
      %i[[] fetch key? has_key? include? member? delete].each do |name|
        define_method(name) do |key, *args, &block|
          EzLogsAgent::IgnoredFields.read(key) unless permitted? # the permitted copy holds only kept fields
          super(key, *args, &block)
        end
      end

      %i[dig slice values_at extract!].each do |name|
        define_method(name) do |*keys, &block|
          keys.flatten.each { |key| EzLogsAgent::IgnoredFields.read(key) } unless permitted?
          super(*keys, &block)
        end
      end

      # Taking or walking the whole hash: every field may be used.
      %i[permit! to_unsafe_h to_unsafe_hash each_pair each each_value values transform_values as_json].each do |name|
        define_method(name) do |*args, &block|
          EzLogsAgent::IgnoredFields.read_all unless permitted? # Active Record walks the permitted copy
          super(*args, &block)
        end
      end
    end

    def self.install
      return if @installed
      return unless defined?(ActionController::Parameters)

      parameters = ActionController::Parameters
      wrapped = parameters.protected_method_defined?(:permit_filters) ? PermitFilters : Permit
      parameters.prepend(wrapped)
      parameters.prepend(Reads)
      @installed = true
    rescue StandardError
      nil
    end

    TEXT_TYPES = %i[string text].freeze

    # Called at the start of each captured request: only a write's permits are read. An app that permits
    # everything (`permit_all_parameters`) is never read: no read of a permitted hash is seen.
    def self.start(write)
      store = RequestStore.store
      store.delete(STORE_KEY)
      store.delete(DEPTH_KEY)
      read = write && !(defined?(ActionController::Parameters) && ActionController::Parameters.permit_all_parameters)
      read ? store[ACTIVE_KEY] = true : store.delete(ACTIVE_KEY)
    rescue StandardError
      nil
    end

    # Rails' own reads inside permit (and ours in `note`) are not the app's.
    def self.inside
      store = RequestStore.store
      store[DEPTH_KEY] = store.fetch(DEPTH_KEY, 0) + 1
      begin
        yield
      ensure
        store[DEPTH_KEY] -= 1
      end
    end

    def self.app_reading?
      store = RequestStore.store
      store[ACTIVE_KEY] && store.fetch(DEPTH_KEY, 0).zero? ? store : nil
    end

    def self.read(key)
      return unless (store = app_reading?)

      (store[STORE_KEY] ||= fresh)[:kept] << key.to_s
    rescue StandardError
      nil
    end

    def self.read_all
      return unless (store = app_reading?)

      (store[STORE_KEY] ||= fresh)[:all_read] = true
    rescue StandardError
      nil
    end

    def self.fresh
      { sent: {}, kept: Set.new, lost: Set.new, all_read: false }
    end

    def self.note(params, permitted)
      store = RequestStore.store
      return unless store[ACTIVE_KEY]

      seen = (store[STORE_KEY] ||= fresh)
      seen[:kept].merge(permitted.keys.map(&:to_s)) if permitted.respond_to?(:keys) # the root's permits keep too
      return if params.key?("controller") && params.key?("action") # the root params: its model hashes are not fields

      params.keys.map(&:to_s).each do |name|
        value = params[name]
        # A nested hash is its own permit's business (or a copy of the root's); only scalars and lists compare.
        next if value.is_a?(Hash) || value.respond_to?(:permitted?)
        next unless name.match?(NAME) && filled?(value)

        (seen[:sent][name] ||= []) << value # every row of a list sends its own
      end
    rescue StandardError
      nil # never disturb the app's parameters
    end

    # After a record's save (create or update, changed or not): a dropped name this record holds is lost
    # only when what it stores now differs from what was sent.
    def self.compare(model)
      seen = RequestStore.store[ACTIVE_KEY] && RequestStore.store[STORE_KEY]
      return unless seen && !seen[:sent].empty?

      seen[:sent].each do |name, values|
        next if seen[:kept].include?(name) || !model.has_attribute?(name)
        next seen[:kept] << name unless TEXT_TYPES.include?(model.class.type_for_attribute(name).type)

        stored = text(model.read_attribute(name))
        # Sent back unchanged (by any row that sent it): nothing lost.
        (values.any? { |value| value.is_a?(String) && text(value) == stored } ? seen[:kept] : seen[:lost]) << name
      rescue StandardError
        seen[:kept] << name # a value we cannot compare is never named
      end
    rescue StandardError
      nil
    end

    # The names lost in this request; nil when none.
    def self.ignored
      seen = RequestStore.store[STORE_KEY]
      return nil if seen.nil? || seen[:all_read]

      names = (seen[:lost] - seen[:kept]).select do |name|
        !PLUMBING.include?(name) && !name.end_with?("_attributes") && !EzLogsAgent::SensitivePatterns.match?(name)
      end
      names.empty? ? nil : names.sort.first(MAX_FIELDS)
    rescue StandardError
      nil
    end

    # A browser sends a textarea's lines with CRLF; an app may strip what it stores.
    def self.text(value)
      value.to_s.gsub("\r\n", "\n").strip
    end

    def self.filled?(value)
      return !value.strip.empty? if value.is_a?(String)
      return value.any? { |v| filled?(v) } if value.is_a?(Array) # a check-box list always sends [""]

      !value.nil?
    end
  end
end
