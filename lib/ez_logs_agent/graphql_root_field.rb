# frozen_string_literal: true

module EzLogsAgent
  # The one root field a GraphQL request's operation calls (`addComment` in
  # `mutation Reply { addComment(...) { id } }`): the API's own name for what was done, where the
  # operation name is whatever the client chose. Sent as `graphql_field`. Same rule and shared
  # vectors as ezlogs-nextjs (`rootFieldOf`, spec/fixtures/graphql_root_field_vectors.json).
  module GraphqlRootField
    # A string, comment, space, comma or number is skipped: a brace inside it is text, never structure.
    TOKEN = /"""(?:\\"""|.)*?"""|"(?:\\.|[^"\\\n])*"|#[^\n\r]*|\.\.\.|[{}()\[\]:@$!=|&]|[_A-Za-z][_0-9A-Za-z]*|-?\d[\w.+-]*|[ \t\n\r,\uFEFF]+|./m.freeze
    SKIPPED = /\A(?:["#]|[ \t\n\r,\uFEFF]|-?\d)/.freeze
    PUNCTUATOR_OR_NAME = /\A[{}()\[\]:@$!=|&_A-Za-z]/.freeze
    NAME = /\A[_A-Za-z]/.freeze
    MAX_LENGTH = 100_000

    module_function

    # @return [String, nil] nil when the operation is not the only one or the named one, calls
    #   several fields, spreads a fragment at its root, or does not parse.
    def of(query, operation_name)
      return nil unless query.is_a?(String) && !query.empty? && query.length <= MAX_LENGTH

      tokens = tokens(query)
      return nil unless tokens

      operations = operations(tokens)
      return nil unless operations

      wanted = operation_name.is_a?(String) && !operation_name.empty? ? operation_name : nil
      picked = wanted ? operations.select { |op| op[:name] == wanted } : operations
      return nil unless picked.size == 1

      root_field(tokens, picked.first[:start])
    rescue StandardError
      nil
    end

    def tokens(query)
      out = []
      query.scan(TOKEN) do |t|
        next if t.match?(SKIPPED)
        return nil if t.length == 1 && !t.match?(PUNCTUATOR_OR_NAME) # not GraphQL

        out << t
      end
      out
    end

    # Each operation's name and the index of its selection set's "{"; nil when the document does not parse.
    def operations(tokens)
      operations = []
      i = 0
      while i < tokens.size
        t = tokens[i]
        if t == "{"
          operations << { name: nil, start: i }
          i = skip_group(tokens, i, "{", "}") or return nil
        elsif %w[query mutation subscription fragment].include?(t)
          i += 1
          name = tokens[i].to_s.match?(NAME) ? tokens[i] : nil
          # Variables, directives and a fragment's type condition, up to the selection set.
          while i < tokens.size && tokens[i] != "{"
            if tokens[i] == "("
              i = skip_group(tokens, i, "(", ")") or return nil
            else
              i += 1
            end
          end
          return nil if i >= tokens.size

          operations << { name: name, start: i } unless t == "fragment"
          i = skip_group(tokens, i, "{", "}") or return nil
        else
          return nil
        end
      end
      operations
    end

    # The index after the group opened at `i`, or nil when it never closes.
    def skip_group(tokens, i, open, close)
      depth = 0
      while i < tokens.size
        if tokens[i] == open
          depth += 1
        elsif tokens[i] == close
          depth -= 1
          return i + 1 if depth.zero?
        end
        i += 1
      end
      nil
    end

    def root_field(tokens, start)
      fields = []
      depth = 0
      parens = 0
      (start...tokens.size).each do |j|
        t = tokens[j]
        case t
        when "{" then depth += 1
        when "}"
          depth -= 1
          break if depth.zero?
        when "(" then parens += 1
        when ")" then parens -= 1
        else
          next unless depth == 1 && parens.zero?
          return nil if t == "..."
          next if !t.match?(NAME) || tokens[j - 1] == "@" || tokens[j - 1] == ":"

          field = tokens[j + 1] == ":" ? tokens[j + 2] : t
          return nil unless field.to_s.match?(NAME)

          fields << field unless field == "__typename"
        end
      end
      fields.size == 1 ? fields.first : nil
    end
  end
end
