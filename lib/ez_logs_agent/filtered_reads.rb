# frozen_string_literal: true

require "request_store"
require "rack/utils"

module EzLogsAgent
  # How many records a GET narrowed by its own query parameters found. A schedule filtered by style that found no
  # classes is a page that loaded fine and showed nothing: without this count it reads as working. For each Active
  # Record load ("YogaClass Load") whose SQL compares a column named as one of the request's query parameters, with
  # that parameter's own value among what it compared (?style=Yin and `WHERE "yoga_classes"."style" = ?` bound to
  # "Yin"; a side query on another value, `status = 'unread'` beside ?status=pending, is not the filter): the model,
  # those parameter names, and how many rows it found (the query's own row_count, set by the built-in adapters of
  # Rails 7.2+; any other adapter, a query that raised, or a later page sends nothing). Never a value, never a record:
  # names the request already sent and a count. Sent as `filtered_reads` (optional).
  module FilteredReads
    STORE_KEY = :ez_logs_filtered_reads
    MAX = 5
    NAME = /\A[a-z][a-z0-9_]{0,40}\z/
    QUOTED = /'(?:[^']|'')*'/
    COMMENT = %r{/\*.*?\*/}m
    OFFSET = /\bOFFSET\s+(\d+)/i
    FROM = /\bFROM\s+(?:["`]?\w+["`]?\.)?["`]?(\w+)/i
    # The adapters whose queries set row_count (any other leaves the 0 it starts at).
    ADAPTERS = %w[PostgreSQL PostGIS Mysql2 Trilogy SQLite].freeze
    # A column a WHERE compares ("yoga_classes"."style" = ?, `teacher_id` IN (...)), its name captured.
    # Only a comparison that keeps what it names: never != / <> / NOT IN / IS (a list without "pending" is no filter
    # by pending).
    COMPARED = /(?:["`]?\w+["`]?\.)?["`]?([a-z_][a-z0-9_]*)["`]?\s*(?:=|>=|<=|>|<(?!>)|\bIN\b|\bI?LIKE\b|\bBETWEEN\b)/i
    # where.not on several columns: NOT ("status" = ? AND "kind" = ?), an exclusion, never a filter by them.
    NEGATED = /\bNOT\s*\([^()]*\)/i
    TAIL = /\b(?:ORDER\s+BY|GROUP\s+BY|LIMIT|OFFSET)\b.*\z/im
    LOAD = /\A(\S+) Load\z/

    def self.install
      return if @installed
      return unless defined?(ActiveSupport::Notifications)

      ActiveSupport::Notifications.subscribe("sql.active_record") { |*args| note_sql(args.last) }
      @installed = true
    end

    # Called at the start of each captured request: only a GET with query parameters is followed.
    def self.start(method, query_string)
      store = RequestStore.store
      store.delete(STORE_KEY)
      return unless method == "GET" && !query_string.to_s.empty?

      params = Rack::Utils.parse_nested_query(query_string.to_s).filter_map do |key, value|
        values = Array(value)
        next unless key.to_s.downcase.match?(NAME) && values.all?(String) # a nested filter[x]: no column name

        chosen = values.reject(&:empty?)
        [key.to_s.downcase, chosen] if chosen.any?
      end.to_h
      store[STORE_KEY] = { params: params, reads: [] } if params.any?
    rescue StandardError
      nil # never disturb the request
    end

    # A finished query: a model's load compared on a followed parameter and its value, with its row count.
    def self.note_sql(payload)
      followed = RequestStore.store[STORE_KEY]
      return unless followed && payload.is_a?(Hash) && followed[:reads].size < MAX

      model = payload[:name].to_s[LOAD, 1]
      count = payload[:row_count]
      return unless model && count.is_a?(Integer) && !payload[:exception] && !payload[:exception_object]
      return unless ADAPTERS.include?(payload[:connection]&.adapter_name)

      sql = payload[:sql].to_s.gsub(COMMENT, "")
      bound = bound_values(payload)
      return if later_page?(sql, bound) || excluded_table?(sql)

      by = compared_columns(sql).select do |column|
        compared = bound.filter_map { |name, value| value if name.casecmp?(column) } + inline_values(sql, column)
        followed[:params][column]&.any? { |value| compared.any? { |c| c.casecmp?(value) || c.delete("%").casecmp?(value) } }
      end
      followed[:reads] << { model: model, by: by.sort, count: count } if by.any?
    rescue StandardError
      nil # never disturb a query
    end

    # [[column, value], ...]: each bound value by the name Active Record gives it (the column, or "LIMIT" / "OFFSET");
    # a value a hand-written condition bound has no name and is left out.
    def self.bound_values(payload)
      binds = Array(payload[:binds])
      values = payload[:type_casted_binds]
      values = Array(values.respond_to?(:call) ? values.call : values)
      binds.each_with_index.filter_map do |bind, i|
        [bind.name.to_s, values[i].to_s] if bind.respond_to?(:name) && bind.name
      end
    end

    # The values written into the SQL right after this column ("style" = 'Yin', teacher_id IN (4, 5), title LIKE '%x%').
    def self.inline_values(sql, column)
      col = Regexp.escape(column)
      sql.scan(/["`.]?\b#{col}["`]?\s*(?:=|\bI?LIKE\b)\s*('(?:[^']|'')*'|\d+)/i).flatten
         .concat(sql.scan(/["`.]?\b#{col}["`]?\s*\bIN\s*\(\s*+(?!SELECT\b)([^)]*)\)/i).flatten.flat_map { |list| list.scan(/'(?:[^']|'')*'|\d+/) })
         .map { |v| v.start_with?("'") ? v[1...-1].gsub("''", "'") : v }
    end

    # A load past the first rows (OFFSET above 0, inline or the bind named "OFFSET"): rows on an earlier page are no
    # filter that found nothing.
    def self.later_page?(sql, bound)
      offset = bound.reverse.find { |name, _| name == "OFFSET" }&.last || sql.scan(OFFSET).flatten.last
      offset.to_s.to_i.positive?
    end

    def self.excluded_table?(sql)
      table = sql[FROM, 1]
      table && EzLogsAgent.configuration.all_excluded_tables.any? { |t| t.to_s == table }
    rescue StandardError
      false
    end

    # The columns a query's WHERE compares, lowercased; [] when it has none.
    def self.compared_columns(sql)
      where = sql.to_s.split(/\bWHERE\b/i, 2)[1]
      return [] unless where

      where.gsub(QUOTED, "''").gsub(NEGATED, "").sub(TAIL, "").scan(COMPARED).flatten.map(&:downcase).uniq - %w[not and or] # "x NOT IN": no column "not"
    end

    # This request's filtered reads, nil when there were none.
    def self.taken
      reads = RequestStore.store[STORE_KEY]&.dig(:reads)
      reads.nil? || reads.empty? ? nil : reads
    rescue StandardError
      nil
    end
  end
end
