# frozen_string_literal: true

require 'monitor'

module EzLogsAgent
  # Thread-safe in-memory event buffer.
  # Stores events until flushed. Drops oldest when full.
  # Never raises exceptions to host application.
  class Buffer
    @queue = []
    @monitor = Monitor.new
    @dropped_since_warn = 0
    @last_drop_warn_at = nil

    class << self
      # Add event to buffer. Drops oldest if full.
      # @param event [Hash] Event hash from EventBuilder
      # @return [void]
      def push(event)
        # Inside an excluded request only the orphans are dropped: an event with no correlation id.
        # A job run there (perform_now) has its own id and keeps its events.
        return if EzLogsAgent::Correlation.excluded? && (event[:correlation_id] || event["correlation_id"]).nil?

        @monitor.synchronize do
          if @queue.size >= max_size
            @queue.shift
            note_dropped(max_size)
          end

          @queue.push(event)
        end
        FlushScheduler.ensure_running
      rescue => error
        log_error("[Buffer] push failed: #{error.class}")
        # Fail open: discard event, never crash host
      end

      # One line a minute while events are dropped, never one per event: a full buffer means
      # EZLogs is unreachable or slow, and the app's logs must not fill with our warnings.
      DROP_WARN_INTERVAL = 60

      # Called inside @monitor.
      def note_dropped(max)
        @dropped_since_warn += 1
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return if @last_drop_warn_at && now - @last_drop_warn_at < DROP_WARN_INTERVAL

        noun = @dropped_since_warn == 1 ? "event" : "events"
        log_warn("[Buffer] Buffer full (#{max}): dropped the #{@dropped_since_warn} oldest #{noun}#{' in the last minute' if @last_drop_warn_at}")
        @last_drop_warn_at = now
        @dropped_since_warn = 0
      end

      # Test-only.
      def reset_drop_warnings!
        @monitor.synchronize do
          @dropped_since_warn = 0
          @last_drop_warn_at = nil
        end
      end

      # Flush all buffered events and clear buffer atomically.
      # @return [Array<Hash>] Array of events (empty if buffer was empty)
      def flush
        events = @monitor.synchronize do
          taken = @queue.dup
          @queue.clear
          taken
        end
        # A measured outside call becomes its event here, off the app's call (OutboundCapture).
        events.filter_map { |e| e.respond_to?(:to_event) ? e.to_event : e }
      rescue => error
        log_error("[Buffer] flush failed: #{error.class}")
        []
      end

      # Current number of buffered events.
      # @return [Integer]
      def size
        @monitor.synchronize { @queue.size }
      rescue => error
        log_error("[Buffer] size failed: #{error.class}")
        0
      end

      # Clear all buffered events.
      # @return [void]
      def clear
        @monitor.synchronize { @queue.clear }
      rescue => error
        log_error("[Buffer] clear failed: #{error.class}")
        # Best effort, ignore failures
      end

      # Returns the most recently pushed event WITHOUT removing it.
      # Used by BulkDatabaseCapturer to backfill the affected-row count
      # after the relation method's return value is known (Rails'
      # payload[:row_count] is unreliable for plain DELETE on PG).
      # Mutating the returned hash in place is intentional and safe —
      # the event hasn't been flushed yet.
      # @return [Hash, nil] The last event, or nil if empty.
      def peek_last
        @monitor.synchronize { @queue.last }
      rescue => error
        log_error("[Buffer] peek_last failed: #{error.class}")
        nil
      end

      private

      def max_size
        EzLogsAgent.configuration.buffer_size
      rescue
        100 # Defensive fallback if configuration unavailable
      end

      def log_warn(message)
        EzLogsAgent::Logger.warn(message) if defined?(EzLogsAgent::Logger)
      rescue
        # Logging must never crash the buffer
      end

      def log_error(message)
        EzLogsAgent::Logger.error(message) if defined?(EzLogsAgent::Logger)
      rescue
        # Logging must never crash the buffer
      end
    end
  end
end
