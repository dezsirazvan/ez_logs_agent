# frozen_string_literal: true

module EzLogsAgent
  # The version of the app that is running (its deployed git commit), sent with every batch so EZLogs sees when a
  # new one first appears: a deploy. Read once per process: `config.app_version`, else EZLOGS_APP_VERSION, else the
  # commit the host puts in the environment, else a Capistrano REVISION file. Nothing else is read, nothing personal
  # is sent; an app with none sends no version. The same rule as ezlogs-nextjs's detectAppVersion.
  module AppVersion
    # Host variables that hold the deployed commit at run time (or, for Kamal, the deploy's own version).
    HOST_VARIABLES = %w[
      KAMAL_VERSION RENDER_GIT_COMMIT HEROKU_BUILD_COMMIT HEROKU_SLUG_COMMIT RAILWAY_GIT_COMMIT_SHA
      VERCEL_GIT_COMMIT_SHA SOURCE_COMMIT
    ].freeze
    # A commit, a tag, a host's deployment id ("<sha>_uncommitted_<hex>" from Kamal on a dirty tree).
    FORMAT = /\A[A-Za-z0-9][A-Za-z0-9._:+\-]{0,99}\z/
    # Not a version: a host's placeholder.
    PLACEHOLDERS = %w[unknown none null undefined].freeze

    def self.current
      return @current if defined?(@current)

      @current = detect
    end

    # Tests only.
    def self.reset!
      remove_instance_variable(:@current) if defined?(@current)
    end

    # A preview the host marks (a Vercel preview, a pull request's app on Render or Heroku): its commit never
    # reached production, so the host's variables are not read there (an explicit version still is). A preview
    # sharing the production key that the host does not mark reads as a deploy: give previews their own key.
    def self.preview?
      (ENV["VERCEL_ENV"].to_s != "" && ENV["VERCEL_ENV"] != "production") || ENV["IS_PULL_REQUEST"] == "true" ||
        ENV["HEROKU_PR_NUMBER"].to_s != ""
    end

    def self.detect
      candidates = [EzLogsAgent.configuration&.app_version, ENV["EZLOGS_APP_VERSION"]]
      unless preview?
        candidates.concat(HOST_VARIABLES.map { |name| ENV[name] })
        # Fly: "registry.fly.io/app:deployment-01H..." names the deploy.
        candidates << ENV["FLY_IMAGE_REF"].to_s.split(":").last if ENV["FLY_IMAGE_REF"].to_s.include?(":")
        candidates << revision_file
      end
      candidates.map { |v| v.to_s.strip }.find { |v| v.match?(FORMAT) && !PLACEHOLDERS.include?(v.downcase) }
    rescue StandardError
      nil
    end

    def self.revision_file
      return nil unless defined?(Rails) && Rails.respond_to?(:root) && Rails.root

      path = Rails.root.join("REVISION")
      File.file?(path) ? File.read(path, 200) : nil
    end
  end
end
