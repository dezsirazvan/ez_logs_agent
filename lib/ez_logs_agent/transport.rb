# frozen_string_literal: true

require "net/http"
require "json"
require "uri"
require "securerandom"

module EzLogsAgent
  # HTTP Transport Client
  #
  # Lowest-level component that sends events to the EzLogs server.
  # Performs a single HTTP POST request with no retries or backoff.
  #
  # Responsibilities:
  # - Serialize events to JSON
  # - POST to server endpoint
  # - Return :success or :failure
  #
  # Does NOT:
  # - Retry failed requests
  # - Implement backoff logic
  # - Read from Buffer
  # - Call Buffer.flush
  # - Raise exceptions to host app
  class Transport
    class << self
      # Send events to the server
      #
      # @param events [Array<Hash>] Array of event hashes
      # @param timeout [Numeric, nil] open/read/write timeout override (seconds)
      # @return [Symbol] :success if 2xx, :rejected for a refusal that can't succeed on retry (4xx
      #   other than 408 and 429), :failure otherwise
      def send(events, timeout: nil)
        return :success if events.nil? || events.empty?

        response = post_events(events, timeout)
        classify_response(response)
      rescue => error
        Logger.error("[Transport] send failed: #{error.class} - #{error.message}")
        :failure
      end

      MAX_BATCH_BYTES = 1_000_000

      # A post's events with each one's JSON, encoded once to size the post: sending reuses it. Its id
      # (batch_id) is the same every time the post is sent: when the server saved it but the reply never
      # arrived (a timeout), the copy sent again saves nothing.
      class Batch < Array
        attr_accessor :encoded, :id
      end

      # Events split into posts of at most about 1 MB (the server refuses a post over 5 MB, and with it
      # every event inside): a busy moment sends several posts, never one refused whole.
      def batches(events)
        return [] if events.nil? || events.empty?

        result = [new_batch]
        size = 0
        events.each do |event|
          # An event JSON can't encode is dropped alone, never the whole post with it.
          json = begin
            JSON.generate(event)
          rescue StandardError, JSON::GeneratorError => e
            Logger.debug("[Transport] dropped an event JSON can't encode: #{e.class}")
            next
          end
          if size + json.bytesize > MAX_BATCH_BYTES && result.last.any?
            result << new_batch
            size = 0
          end
          result.last << event
          result.last.encoded << json
          size += json.bytesize + 1
        end
        result.reject(&:empty?)
      rescue StandardError
        []
      end

      private

      def new_batch
        batch = Batch.new
        batch.encoded = []
        batch.id = SecureRandom.uuid
        batch
      end

      def post_events(events, timeout)
        uri = build_uri
        http = build_http_client(uri, timeout)
        request = build_request(uri, events)

        http.request(request)
      end

      def build_uri
        server_url = EzLogsAgent.configuration.server_url
        raise "server_url not configured" if server_url.nil? || server_url.empty?

        URI.parse("#{server_url}/api/events")
      rescue => error
        raise "Invalid server_url: #{error.message}"
      end

      def build_http_client(uri, timeout = nil)
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = (uri.scheme == "https")
        http.open_timeout = timeout || 5
        http.read_timeout = timeout || 10
        http.write_timeout = timeout if timeout
        http
      end

      def build_request(uri, events)
        request = Net::HTTP::Post.new(uri.path)
        request["Content-Type"] = "application/json"

        token = EzLogsAgent.configuration.project_token
        request["Authorization"] = "Bearer #{token}" if token

        encoded = events.is_a?(Batch) && events.encoded&.size == events.size ? events.encoded : nil
        # The app's version (AppVersion), when known: EZLogs sees a deploy when a new one first arrives.
        version = AppVersion.current
        # The post's id (Batch#id), the same when it is sent again.
        fields = { app_version: version, batch_id: events.is_a?(Batch) ? events.id : nil }.compact
        head = "{#{fields.map { |key, value| "\"#{key}\":\"#{value}\"," }.join}" # AppVersion::FORMAT, a UUID: nothing to escape
        request.body = encoded ? "#{head}\"events\":[#{encoded.join(',')}]}" : JSON.generate(fields.merge(events: events))
        request
      end

      # A 207 is a post EZLogs answered but kept only part of (or none): its events are not sent again (they would
      # be refused again), so the first refusal is written to the app's log, at the first one in a process and
      # then at most once an hour. The server's words name a rule, never a value from the event.
      REFUSED_LOG_SECONDS = 3600

      def report_refused_events(response)
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return if @refused_logged_at && now - @refused_logged_at < REFUSED_LOG_SECONDS

        @refused_logged_at = now
        body = JSON.parse(response.body.to_s)
        errors = body["errors"].is_a?(Array) ? body["errors"] : []
        first = errors.first.is_a?(Hash) ? Array(errors.first["messages"]).first : nil
        Logger.error("[Transport] EZLogs kept #{body['created'].to_i} event(s) of a post and refused #{errors.size}" \
                     "#{first ? ", the first because: #{first.to_s[0, 300]}" : ''}. Update ez_logs_agent; if it stays, " \
                     "write to hello@ezlogs.io (written once an hour at most)")
      rescue StandardError
        nil
      end

      def classify_response(response)
        status = response.code.to_i

        if status >= 200 && status < 300
          Logger.debug("[Transport] send succeeded (#{status})")
          report_refused_events(response) if status == 207
          :success
        elsif status >= 400 && status < 500 && ![408, 429].include?(status)
          Logger.error("[Transport] send refused (#{status}), not retried")
          :rejected
        else
          Logger.error("[Transport] send failed (#{status})")
          :failure
        end
      end
    end
  end
end
