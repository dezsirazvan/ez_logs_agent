# frozen_string_literal: true

module EzLogsAgent
  # A row change is sent only once its transaction commits, so a rolled-back write (a failed step
  # later in the transaction, ActiveRecord::Rollback, a rolled-back savepoint) never reads as done.
  # Kept on the transaction itself, never on the record: the change waits as a Waiter enrolled with
  # add_transaction_record, the way a model's own after_commit waits (a savepoint's commit hands it to
  # its parent, the outermost commit sends it, a rollback drops it), on every Rails version. Unlike a
  # transaction's after_commit block (Rails 7.2+), a Waiter is still told of the commit when another
  # model's after_commit raises (Rails' ensure path), so a committed change is never lost. No callback
  # is added to any model.
  module Transactional
    # Past this many waiting changes in one transaction or savepoint (an import), the rest go out at
    # once: memory stays bounded, and a rollback of such a run is rare.
    MAX_WAITING = 10_000
    # And past this many waiting in the whole process (25 Sidekiq threads each in a long import), the
    # same: sent at once, never held. Bounded memory whatever the concurrency.
    MAX_WAITING_PROCESS = 50_000
    # At the process limit, the count is taken again from the Waiters still held, at most this often.
    RECOUNT_EVERY = 1.0
    COUNTS = ObjectSpace::WeakMap.new
    # Every Waiter not yet told, held weakly: a transaction Rails throws away without committing or
    # rolling back (the connection lost during COMMIT) never tells its Waiters, and they are freed with
    # it. The count follows what is really held, so such a loss can never fill the process limit for
    # good (which would send later changes at once, rolled back or not).
    WAITERS = ObjectSpace::WeakMap.new
    @process_waiting = 0
    @recounted_at = nil
    @process_lock = Mutex.new

    module_function

    # For a model's own connection, without leasing one permanently (apps that set
    # ActiveRecord.permanent_connection_checkout = :disallowed refuse Model.connection).
    def push_for(klass, event)
      if klass.respond_to?(:with_connection)
        klass.with_connection { |connection| push(connection, event) }
      else
        push(klass.connection, event)
      end
    rescue StandardError
      EzLogsAgent::Buffer.push(event)
    end

    def push(connection, event)
      return unless event

      transaction = connection.respond_to?(:current_transaction) ? connection.current_transaction : nil
      waiter = Waiter.new(event)
      if enrolls?(connection, transaction) && waiting!(transaction, waiter)
        begin
          connection.add_transaction_record(waiter)
        rescue StandardError
          waiter.rolledback! # not enrolled: counted out, then sent at once below
          raise
        end
      else
        EzLogsAgent::Buffer.push(event)
      end
    rescue StandardError
      EzLogsAgent::Buffer.push(event)
    end

    # An open transaction that takes records (add_transaction_record); outside one, sent at once.
    def enrolls?(connection, transaction)
      transaction.respond_to?(:open?) && transaction.open? && transaction.respond_to?(:add_record) &&
        connection.respond_to?(:add_transaction_record)
    end

    # One waiting change, answering the calls a transaction makes on its records:
    # sent once when the outermost transaction commits, dropped when its own transaction (or a
    # savepoint holding it) rolls back. Never raises into the app's commit or rollback.
    class Waiter
      def initialize(event)
        @event = event
        @done = false
      end

      def done? = @done

      # Only through Transactional.finish!, under its lock: done and counted out in one step, so a
      # recount never sees one without the other.
      def done! = (@done = true)

      def trigger_transactional_callbacks? = true
      def before_committed!; end

      def committed!(**)
        EzLogsAgent::Transactional.release(@event) if EzLogsAgent::Transactional.finish!(self) # committed: it happened
      end

      def rolledback!(**)
        EzLogsAgent::Transactional.finish!(self)
      end
    end

    # Runs inside the app's commit: never raises into it.
    def release(event)
      EzLogsAgent::Buffer.push(event)
    rescue StandardError => e
      EzLogsAgent::Logger.error("[Transactional] release failed: #{e.class}")
    end

    # Marks a Waiter done and counts it out, once; false when it was already done. Never raises.
    def finish!(waiter)
      @process_lock.synchronize do
        next false if waiter.done?

        waiter.done!
        @process_waiting = [@process_waiting - 1, 0].max
        true
      end
    rescue StandardError
      false
    end

    # Counts a change waiting on this transaction; false once it holds MAX_WAITING, or the process
    # holds MAX_WAITING_PROCESS.
    def waiting!(transaction, waiter)
      count = COUNTS[transaction].to_i
      return false if count >= MAX_WAITING

      return false unless @process_lock.synchronize do
        recount_process_waiting if @process_waiting >= MAX_WAITING_PROCESS
        next false if @process_waiting >= MAX_WAITING_PROCESS

        @process_waiting += 1
        WAITERS[waiter] = true
        true
      end

      COUNTS[transaction] = count + 1
      true
    end

    # Called under @process_lock. Waiters freed with a thrown-away transaction are gone from WAITERS
    # once the garbage collector has run.
    def recount_process_waiting
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return if @recounted_at && now - @recounted_at < RECOUNT_EVERY

      @recounted_at = now
      held = 0
      WAITERS.each_key { |waiter| held += 1 unless waiter.done? }
      @process_waiting = held
    end

    # Test-only.
    def process_waiting = @process_lock.synchronize { @process_waiting }

    # Test-only.
    def reset_recount! = @process_lock.synchronize { @recounted_at = nil }
  end
end
