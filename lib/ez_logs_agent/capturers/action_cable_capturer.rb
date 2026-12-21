# frozen_string_literal: true

module EzLogsAgent
  module Capturers
    # Action Cable channel actions (a chat message, a live form): their writes run on Action Cable's
    # worker threads, outside any request, so they had no correlation and were stored but never
    # shown. Each channel action is one action, named by the person the connection belongs to
    # (the app's actor_from_request hook, called with the connection's own request env).
    module ActionCableCapturer
      CORRELATION_KEY = EzLogsAgent::Command::CORRELATION_KEY
      STARTED_KEY = EzLogsAgent::Command::STARTED_KEY
      ACTOR_KEY = EzLogsAgent::Command::ACTOR_KEY

      # Prepended to ActionCable::Channel::Base: the action runs exactly as before.
      module ChannelAction
        def perform_action(data)
          started = EzLogsAgent::Capturers::ActionCableCapturer.start(self)
          super
        ensure
          EzLogsAgent::Command.finish if started
        end
      end

      module_function

      # When Action Cable's channel class loads (at once if it already has), never by naming it here:
      # naming it during boot loads it early, which Rails warns about.
      def install
        ::ActiveSupport.on_load(:action_cable_channel) do
          prepend(ChannelAction) unless self <= ChannelAction
        rescue StandardError => e # runs later, outside this method's rescue: never break Action Cable's load
          EzLogsAgent::Logger.error("[ActionCableCapturer] install failed: #{e.class}")
        end
      rescue StandardError => e
        EzLogsAgent::Logger.error("[ActionCableCapturer] install failed: #{e.class}")
      end

      # @return [Boolean] whether this call started the action's scope
      def start(channel)
        return false unless EzLogsAgent.configuration.capture_database
        return false if EzLogsAgent::Correlation.current

        id = EzLogsAgent::Correlation.generate
        EzLogsAgent::Correlation.current = id
        store = RequestStore.store
        store[CORRELATION_KEY] = id
        store[STARTED_KEY] = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        actor = actor_for(channel)
        store[ACTOR_KEY] = actor if actor
        true
      rescue StandardError => e
        EzLogsAgent::Logger.debug("[ActionCableCapturer] start failed: #{e.class}")
        false
      end

      # The person behind a connection, asked of the app's hook once per connection (its person
      # doesn't change while it is open), not on every message: a busy channel (typing, cursors)
      # would otherwise run the hook, often a database read, on each one. Kept on the connection
      # object itself, so it lives exactly as long. No person found is asked again (someone may
      # sign in on the page).
      ACTOR_IVAR = :@__ezlogs_actor

      def actor_for(channel)
        hook = EzLogsAgent.configuration.actor_from_request
        return nil unless hook.respond_to?(:call)

        connection = channel.connection
        known = connection.instance_variable_get(ACTOR_IVAR)
        return known if known

        env = connection.respond_to?(:env) ? connection.env : nil
        actor = env && hook.call(env, nil)
        actor = actor.is_a?(Hash) && EzLogsAgent::ActorValidator.valid?(actor) ? EzLogsAgent::ActorValidator.sanitize(actor) : nil
        connection.instance_variable_set(ACTOR_IVAR, actor) if actor && !connection.frozen?
        actor
      rescue StandardError
        nil
      end
    end
  end
end
