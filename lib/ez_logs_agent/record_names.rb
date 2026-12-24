# frozen_string_literal: true

require "json"
require "net/http"
require "uri"

module EzLogsAgent
  # The names of rows that existed before the app was connected, sent once at install (server: POST
  # /api/record_names, RecordNameSnapshot). Names are otherwise learned only from captured changes, so a row
  # nobody changes since (a class, a plan) stays unnamed where another row points at it ("Booked class #8").
  # The same rules as ezlogs-nextjs `install-triggers` and the Supabase install's ezlogs.send_record_names,
  # through ActiveRecord so any database works: only tables another model points at (belongs_to), never a
  # table of people or accounts, nor one with a person's name, email or phone column; a single-column primary
  # key; the name column in the server's order (name, title, number, label, <record>number); at most 1,000 rows
  # a table and 10,000 in all. The server drops lists of phones or addresses, ids and secrets again.
  module RecordNames
    PER_TABLE = 1000
    TOTAL = 10_000
    NAME_COLUMNS = %w[name title number label].freeze
    # The server's RecordNameSnapshot::PEOPLE_TABLE_NOUNS (a server spec keeps the lists the same).
    PEOPLE = /\A(user|owner|author|creator|assignee|reporter|account|company|tenant|organization|org|team|workspace|member|customer|client|profile|person|contact|employee|recipient|invitee|inviter|sender|approver|reviewer|requester|actor|parent|people)\z/
    PERSON_COLUMN = /(firstname|lastname|fullname|givenname|familyname|displayname|email|phone)/
    SENSITIVE_KEY = /(password|passwd|secret|token|api_?key|private_?key|salt|hash)/i
    PERSONAL_TABLE = /(phones?|address(es)?|ips?)\z/i
    SECRET_TABLE = /(token|secret|password|session|credential|api_?key)s?\z/i

    module_function

    def singular(name)
      t = name.to_s.downcase.delete("_")
      return "#{t[0...-3]}y" if t.end_with?("ies")
      return t if t.match?(/(ss|us|is)\z/)
      return t[0...-2] if t.match?(/(xes|ches|shes|sses)\z/)
      return t[0...-1] if t.end_with?("s")

      t
    end

    def people_table?(table)
      [table.to_s, table.to_s.sub(/\A.*_/, "")].any? { |n| singular(n).match?(PEOPLE) }
    end

    # Every column the table has, ignored_columns too (a model that hides its `email` still keeps one).
    def columns(model)
      model.connection.columns(model.table_name).map(&:name)
    end

    # The column a row is named by, or nil: never one that names a secret or a person's document
    # ("passports.number" reads as passport_number), by the agent's own rules for captured values.
    def name_column(model)
      norm = columns(model).to_h { |c| [c.downcase.delete("_"), c] }
      order = NAME_COLUMNS + ["#{singular(model.table_name)}number"]
      column = order.lazy.map { |n| norm[n] }.find { |c| c && c != model.primary_key }
      return nil unless column

      table = model.table_name.to_s.split(".").last.to_s
      qualified = [table, table.split("_").last.to_s].map { |t| "#{t.singularize}_#{column}" }
      sensitive = [column, *qualified].any? { |k| k.match?(SENSITIVE_KEY) || PersonalFields.personal_key?(k) || SensitivePatterns.match?(k) }
      sensitive ? nil : column
    end

    # Models whose rows another model points at, by the rules above. None when the app captures no database
    # changes, or splits tenants with Apartment (a database or a schema each): ids repeat across tenants, a name
    # could attach to another tenant's record.
    def named_models
      config = EzLogsAgent.configuration
      return [] unless config.capture_database
      return [] if defined?(::Apartment::Tenant)

      models = ActiveRecord::Base.descendants.select do |m|
        !m.abstract_class? && m.table_exists?
      rescue StandardError
        false
      end
      pointed = models.each_with_object({}) do |m, out|
        m.reflect_on_all_associations(:belongs_to).each do |a|
          next if a.polymorphic?

          target = begin
            a.klass
          rescue StandardError
            nil
          end
          # The table's own references (an STI subclass pointing at its base) point at nothing else.
          out[target.table_name.to_s] = true if target && target.table_name != m.table_name
        end
      end
      excluded = config.all_excluded_tables.map(&:to_s)
      by_table = models.group_by { |m| m.table_name.to_s }
      by_table.filter_map do |table, on_table|
        # The model that lives on this table (a subclass with a table of its own is its own base here).
        m = on_table.map(&:base_class).find { |k| k.table_name.to_s == table } || on_table.first
        next unless pointed.key?(table) && m.primary_key.is_a?(String) && !Configuration.excluded_model?(m, excluded)
        next if people_table?(table) || table.match?(PERSONAL_TABLE) || table.match?(SECRET_TABLE)
        # A model of people on a table named otherwise (Customer on "clientes", Person < Party).
        next if (on_table + on_table.flat_map(&:descendants)).any? { |k| people_table?(k.name.to_s.demodulize.underscore) }
        next if columns(m).any? { |c| c.downcase.delete("_").match?(PERSON_COLUMN) }
        next if m.primary_key.match?(SENSITIVE_KEY)
        # One row per person (an instructor for a user): its names are people's names.
        next if one_per_person?(m)

        m if name_column(m)
      end
    end

    def one_per_person?(model)
      unique = model.connection.indexes(model.table_name).select { |i| i.unique && i.columns.is_a?(Array) && i.columns.size == 1 }.map { |i| i.columns.first }
      model.reflect_on_all_associations(:belongs_to).any? do |a|
        !a.polymorphic? && unique.include?(a.foreign_key.to_s) && (people_table?(a.klass.table_name) rescue false)
      end
    rescue StandardError
      true # unsure: hide more
    end

    # [{ table:, id:, name: }], never raising: a table it cannot read is left out.
    def collect
      names = []
      named_models.each do |m|
        room = [PER_TABLE, TOTAL - names.size].min
        break if room <= 0

        column = name_column(m)
        begin
          m.unscoped.order(m.primary_key => :desc).limit(room).pluck(m.primary_key, column).each do |id, name|
            id = id.to_s
            name = name.to_s.strip[0, 120]
            names << { table: m.table_name.to_s, id: id, name: name } if !id.empty? && !name.empty? && id.size <= 200 && name != id
          end
        rescue StandardError
          next
        end
      end
      names
    end

    # The install's step (rake ez_logs_agent:test_connection, :send_record_names): collect, send, say how it went.
    # Never raises, so it never fails the install's test.
    def report(out = $stdout)
      out.puts "Step 3: Sending the names of records that already exist..."
      Rails.application.eager_load! if defined?(Rails) && Rails.respond_to?(:application) && Rails.application
      names = collect
      return out.puts("   No records to name yet\n\n") if names.empty?

      result = send_names(names)
      if result[:error]
        out.puts "   Could not send them (#{result[:error]}); run `bin/rails ez_logs_agent:send_record_names` later\n\n"
      else
        tables = names.map { |n| n[:table] }.uniq.size
        stored = result[:stored]
        out.puts "✅ #{tables} #{tables == 1 ? 'table' : 'tables'}, #{stored} new #{stored == 1 ? 'name' : 'names'}\n\n"
      end
    rescue StandardError, ScriptError => e
      out.puts "   Skipped (#{e.class}); run `bin/rails ez_logs_agent:send_record_names` later\n\n"
    end

    # POSTs the names. Returns how many the server stored, or an error message.
    def send_names(names)
      config = EzLogsAgent.configuration
      uri = URI.parse("#{config.server_url.to_s.chomp('/')}/api/record_names")
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = 5
      http.read_timeout = 30
      request = Net::HTTP::Post.new(uri.path)
      request["Content-Type"] = "application/json"
      request["Authorization"] = "Bearer #{config.project_token}"
      request.body = JSON.generate(names: names)
      response = http.request(request)
      return { error: "the server answered #{response.code}" } unless response.code.to_i.between?(200, 299)

      stored = (JSON.parse(response.body)["stored"] rescue nil)
      { stored: stored.is_a?(Integer) ? stored : 0 }
    rescue StandardError => e
      { error: e.message }
    end
  end
end
