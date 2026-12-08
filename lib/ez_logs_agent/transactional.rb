# frozen_string_literal: true

module EzLogsAgent
  # A row change is sent only once its transaction commits, so a rolled-back write (a failed step
  # later in the transaction, ActiveRecord::Rollback, a rolled-back savepoint) never reads as done.
  # Kept on the transaction itself (Rails 7.2+: ActiveRecord::Transaction#after_commit, which runs
  # after the outermost commit and never after a rollback), never on the record: two objects for one
  # row, or a record reused across savepoints, lose nothing. No callback is added to any model.
  # Older Rails has no such hook: changes are sent at once, as before.
  module Transactional
    # Past this many waiting changes in one transaction (an import), the rest go out at once: memory
    # stays bounded, and a rollback of such a run is rare.
    MAX_WAITING = 10_000
    # And past this many waiting in the whole process (25 Sidekiq threads each in a long import), the
    # same: sent at once, never held. Bounded memory whatever the concurrency.
    MAX_WAITING_PROCESS = 50_000
    COUNTS = ObjectSpace::WeakMap.new
    ROLLBACK_HOOKED = ObjectSpace::WeakMap.new
    @process_waiting = 0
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
      user = transaction.respond_to?(:user_transaction) && transaction.open? ? transaction.user_transaction : nil
      unless user.respond_to?(:after_commit) && waiting!(user)
        EzLogsAgent::Buffer.push(event)
        return
      end

      user.after_commit { EzLogsAgent::Transactional.release(event) }
    rescue StandardError
      EzLogsAgent::Buffer.push(event)
    end

    # Runs inside the app's commit: never raises into it.
    def release(event)
      process_released(1)
      EzLogsAgent::Buffer.push(event)
    rescue StandardError => e
      EzLogsAgent::Logger.error("[Transactional] release failed: #{e.class}")
    end

    # Counts a change waiting on this transaction; false once it holds MAX_WAITING, or the process
    # holds MAX_WAITING_PROCESS.
    def waiting!(transaction)
      count = COUNTS[transaction].to_i
      return false if count >= MAX_WAITING

      return false unless @process_lock.synchronize do
        next false if @process_waiting >= MAX_WAITING_PROCESS

        @process_waiting += 1
        true
      end

      COUNTS[transaction] = count + 1
      hook_rollback(transaction)
      true
    end

    # A rolled-back transaction's changes are never released: count them out of the process total.
    def hook_rollback(transaction)
      return if ROLLBACK_HOOKED[transaction] || !transaction.respond_to?(:after_rollback)

      ROLLBACK_HOOKED[transaction] = true
      transaction.after_rollback { EzLogsAgent::Transactional.process_released(COUNTS[transaction].to_i) }
    rescue StandardError
      nil
    end

    def process_released(count)
      @process_lock.synchronize { @process_waiting = [@process_waiting - count, 0].max }
    rescue StandardError
      nil
    end

    # Test-only.
    def process_waiting = @process_lock.synchronize { @process_waiting }
  end
end
