# frozen_string_literal: true

require "timeout"

module EzLogsAgent
  # FlushScheduler orchestrates periodic flushing of buffered events to the server.
  #
  # Responsibilities:
  # - Start a single background thread that wakes up every `send_interval` seconds
  # - Flush Buffer and send events via RetrySender
  # - Shut down cleanly when requested
  #
  # Non-responsibilities:
  # - Does NOT retry (RetrySender handles that)
  # - Does NOT interpret Transport results
  # - Does NOT manage Rails lifecycle (Railtie handles that)
  # - Does NOT mutate or inspect events
  class FlushScheduler
    # Exit budget: wait this long for the loop thread, then cap the final send
    STOP_JOIN_SECONDS = 2
    FINAL_FLUSH_SECONDS = 3
    # The process that loaded the app: a Resque worker loads it, then forks a child per job.
    LOADED_IN_PID = Process.pid
    START_LOCK = Mutex.new # two threads buffering at once start one flush thread (ensure_running)

    class << self
      # Start the background flush thread
      # Idempotent: safe to call multiple times
      def start
        return if running?

        @stop_requested = false
        @thread = Thread.new { run_loop }

        Logger.debug("[FlushScheduler] Started")
      rescue => error
        Logger.error("[FlushScheduler] Failed to start: #{error.class} - #{error.message}")
      end

      # Stop the background flush thread, then send what is still buffered
      # Blocks until thread exits
      # Idempotent: safe to call multiple times
      def stop
        # Under START_LOCK: a push restarting a gone thread (ensure_running) never starts one after this.
        thread = START_LOCK.synchronize do
          next nil unless @thread

          @stop_requested = true
          @thread
        end
        return unless thread

        begin
          thread.wakeup # cut the interval sleep short so exit isn't delayed
        rescue ThreadError
          nil # thread already dead (e.g. the loop crashed): still drain below
        end
        thread.join(STOP_JOIN_SECONDS)
        @thread = nil

        # Events buffered since the last tick would otherwise be lost at
        # exit (rails runner, rake, deploy restarts). One attempt, short
        # HTTP timeouts, and a hard cap (DNS isn't covered by
        # open_timeout), so a down server can't stall shutdown.
        Timeout.timeout(FINAL_FLUSH_SECONDS) { Transport.batches(Buffer.flush).each { |batch| Transport.send(batch, timeout: 1) } }

        Logger.debug("[FlushScheduler] Stopped")
      # Exception, not only StandardError: at exit an error that is not a StandardError (a test
      # suite's WebMock::NetConnectNotAllowedError, Timeout::Error) must never become the process's
      # exit status (a passing test run reported as failed).
      rescue Exception => error # rubocop:disable Lint/RescueException
        Logger.error("[FlushScheduler] Failed to stop: #{error.class}")
      end

      # Sends what is buffered now, on this thread, bounded like the exit flush: for a process that
      # ends without at_exit (a Resque child, `exit!`) right after its job.
      def flush_now_bounded
        Timeout.timeout(FINAL_FLUSH_SECONDS) { Transport.batches(Buffer.flush).each { |batch| Transport.send(batch, timeout: 1) } }
      rescue Exception => error # rubocop:disable Lint/RescueException
        raise if error.is_a?(SystemExit) || error.is_a?(SignalException)

        Logger.error("[FlushScheduler] Flush failed: #{error.class}")
      end

      # Resque runs each job in a forked child that ends with `exit!` (no at_exit, no flush thread
      # tick): its job's events are sent when the job ends. A child is a fork of the worker that
      # loaded the app, under Resque's process name; a worker running jobs in itself
      # (FORK_PER_JOB=false) is not one, its flush thread sends them.
      def resque_child?
        defined?(::Resque::Worker) && Process.pid != LOADED_IN_PID && $PROGRAM_NAME.to_s.start_with?("resque")
      rescue StandardError
        false
      end

      # Starts the flush thread again when it was started and is gone, unless it was told to stop. A
      # process forked past Ruby's fork hook (Process.daemon, which `rails server -d` uses) keeps the
      # started thread's object but not the thread: without this it would buffer every event and send none.
      def ensure_running
        return unless @thread && !@stop_requested && !@thread.alive?

        START_LOCK.synchronize { start unless running? || @stop_requested }
      end

      # Check if the scheduler is currently running
      def running?
        @thread&.alive? == true
      end

      private

      # Background loop: sleep → flush → send → repeat
      def run_loop
        loop do
          break if @stop_requested

          sleep_interval
          break if @stop_requested

          flush_and_send
        end
      rescue => error
        Logger.error("[FlushScheduler] Loop crashed: #{error.class}")
      end

      # Sleep for configured interval
      def sleep_interval
        interval = send_interval
        sleep(interval)
      rescue => error
        Logger.error("[FlushScheduler] Sleep failed: #{error.class}")
        sleep(5) # Defensive fallback
      end

      # Flush buffer and send events
      def flush_and_send
        events = Buffer.flush
        return if events.nil? || events.empty?

        Transport.batches(events).each { |batch| RetrySender.send(batch) }
      # Any error of a send (a test's WebMock refusal is an Exception) ends this tick only, never
      # the flush thread: it keeps sending later. A Thread#kill or exit is not rescued here.
      rescue Exception => error # rubocop:disable Lint/RescueException
        raise if error.is_a?(SystemExit) || error.is_a?(SignalException)

        Logger.error("[FlushScheduler] Flush and send failed: #{error.class}")
      end

      # Get send_interval from configuration with defensive fallback
      def send_interval
        interval = EzLogsAgent.configuration.send_interval
        return 5 if interval.nil?
        return 5 if !interval.is_a?(Numeric)
        return 5 if interval <= 0

        interval
      rescue => error
        Logger.error("[FlushScheduler] Failed to read send_interval: #{error.message}")
        5
      end
    end
  end
end
