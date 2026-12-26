# Changelog

All notable changes to this project will be documented in this file.

## [0.2.51] — 2026-12-26

### Added
- **How many records a filtered read found.** A schedule filtered by style that found no classes was a page that
  loaded fine (200), so it read as working while people saw nothing. On a GET with query parameters, each Active
  Record load whose SQL compares a column named as one of those parameters, with that parameter's own value among
  what it compared (`?style=Yin` and `WHERE "yoga_classes"."style" = ?` bound to "Yin"), is sent as `filtered_reads`:
  the model, the parameter names, and the row count the query itself reported. A side query on another value
  (`status = 'unread'` beside `?status=pending`), a later page (OFFSET above 0), a query that raised, a table in
  `excluded_tables` and an adapter that sets no row count (only PostgreSQL, PostGIS, MySQL2, Trilogy and SQLite do,
  on Rails 7.2 or later) send nothing. Never a value and never a record. At most 5 a request. EZLogs then reads
  "Viewed home page, filtered by style: no yoga classes found".

### Fixed
- **A refusal carries the app's own sentence.** A save refused by a `:base` validation ("You have no class credits left.
  Please buy a class pack to book.") reached EZLogs as "rejected" with no reason, because a `:base` message was never
  sent; ezlogs-nextjs already sends a form's own message. A `:base` message is now sent, first, when it plainly names
  no one: no email address, no long number (a phone), no capital letter except where a sentence starts (a name,
  wherever the app took it from), no letter of a script without capitals, and no whole stored value of the record or
  of a loaded record it has one of. Anything else is held back, and a failure while checking never costs the field
  messages. The trade-off, decided: a sentence that names a product or a place ("Yin Flow is full") is held back too.
  Not seen: a name that opens a sentence ("Sorry. Dana booked it first") or a name written in lower case that is not
  stored on the record, the same sentences a redirect's alert already sends whole.

## [0.2.50] — 2026-12-24

### Added
- **The names of records that existed before EZLogs, sent once at install.** A Rails app installed onto existing data
  read "Created booking #7" until each class row changed again, while a Next.js or Supabase app sends those names at
  install. `bin/rails ez_logs_agent:test_connection` (the install prompt's check) now has a step 3 that sends them, and
  `bin/rails ez_logs_agent:send_record_names` sends them again. The rules are the same as ezlogs-nextjs and the Supabase
  install: only tables another model points at (`belongs_to`), never a table of people or accounts, nor one with a
  person's name, email or phone column, nor one row per person; the name column in the server's order; at most 1,000
  rows a table and 10,000 in all; tables in `excluded_tables` left out. It never fails the test. After it, the booking
  reads "Created booking for yoga class 'Yin & Restore'".

## [0.2.49] — 2026-12-24

### Fixed
- **A record is named by its stored columns before the app's methods.** The name chain (name, title, number, label,
  `<model>_number`) called an app's `name` method before reading a stored `number` column, so an order whose model
  builds `name` from its customer (Spree's `Order#name`, the bill address's full name) was named "Ben Okafor" instead
  of "R1003". Every stored column of the chain is now read first, then the methods, as ezlogs-nextjs and the Supabase
  install already do (columns only): the same row has the same name on every stack, and a person's name is no longer
  read into a record's name when the record has its own. The trade-off, decided: a model whose `name` is a method and
  that stores a `title` or `label` column (a contact's job title) is now named by that column, as on the other stacks.

## [0.2.48] — 2026-12-24

### Fixed
- **A code in the URL path is masked.** A route that carries an invite or join code as a path parameter
  (`/join/:join_code`, `/r/:code`) sent the code in the request's `path` and referer, and anyone with it could join.
  A path parameter named `code` or ending in `_code` is now `[FILTERED]` there, whatever its word. A harmless one
  (`country_code`) only loses its value.
- **A secret in the page a request came from is masked by the app's routes.** The referer of every request made
  from `/join/<code>` (the redirect after joining, any link on that page) carried the code, though that request's
  own route had none. The agent now matches the referer against the app's routes that have a secret parameter (by
  their path pattern only: no app code runs, and an app without such a route pays nothing) and masks it by the same
  rules. A mounted engine's own routes are not read.

## [0.2.47] — 2026-12-24

### Fixed
- **A secret in the URL path is masked.** A route that carries a key or a token as a path parameter
  (`/rooms/:room_id/:bot_key/messages`, `/passwords/:token`) sent its value in the request's `path`, even when the
  same parameter in a form was hidden. A path segment is now `[FILTERED]` when its path parameter would be hidden
  in a form (the agent's own list, the app's `filter_parameters`) or its name ends in the word "key" (`bot_key`,
  as Rails' default `:_key`), in the path and in the referer. A parameter named as an id (`id`, `author_id`) is
  kept (a Rails signed id, `:signed_id`, is a token and is masked), and so is every other segment. Rails routes only (a Grape or Sinatra app has no path parameters).
  Same rule as ezlogs-nextjs 0.4.40.
- **`update_all` on a model with optimistic locking is captured.** Rails adds `lock_version = COALESCE(lock_version,
  0) + 1` to every `update_all` of a model with optimistic locking (its locking column, `lock_version` by default), and the rule that drops counter-cache bumps
  (a `COALESCE(...) + N` in the SET) dropped the whole update with it: an app whose records use optimistic locking
  (Redmine's issues) had none of its bulk updates recorded, from a request, a job or a console. The lock column no
  longer counts as a counter bump, and it is left out of the captured SET (Rails' plumbing, never the app's change);
  a real counter bump is still dropped, whatever it touches. An `update_all` that sets only the lock column changes
  nothing the app means and is no longer captured.
- **`created_on` / `updated_on` are Rails timestamps.** Rails stamps them as it stamps `created_at` / `updated_at`
  (Redmine names its stamps so), and they were captured as changes ("rescheduled the updated date"). The model's own
  Rails timestamps (`created_at`, `updated_at`, `created_on`, `updated_on`, those it has) are now left out of a row's
  changes and first values.

## [0.2.46] — 2026-12-23

### Fixed
- **A sign-up and an email confirmation name who did them.** Devise signs no one in when a sign-up waits for its email
  confirmation, nor when the confirmation link is opened, so both were recorded with no actor, though the account is
  known. When no one is signed in and Devise's own account action went through (a sign-up saved, a confirmation
  confirmed, a password reset or unlock link used), the app's actor hook is now asked about that account, as it is
  after a sign-out: the same id and name the person gets when signed in. Someone signed in keeps being named; a
  refused form or a used link names no one. Wire format unchanged. Two cases to know: a link a mail scanner opens
  first is named as the account's (the link went to that mailbox); a sign-up submitted by someone signed in under
  another Devise scope your hook does not read (an admin) is named as the new account's.

## [0.2.45] — 2026-12-22

### Fixed
- **`rails ez_logs_agent:test_connection` no longer says "All checks passed!" for a post EZLogs refused.** It sent a
  made-up test event in an old shape that EZLogs refused (207) while the task read any 2xx as a pass. It now posts
  no events: it proves the address and the key, stores nothing, and says where actions come from (wherever the key
  is set, as people use the app).
- **A post EZLogs kept only part of is written to the app's log.** A 207 (some or all events refused) counted as
  sent with no word anywhere. The first refusal's reason (a rule of EZLogs', never a value from the event) is now
  logged at the first one in a process, then at most once an hour. Refusals with another status were already
  logged. Wire format unchanged.

## [0.2.44] — 2026-12-21

### Added
- **Each request says which route it matched** (`route`, an optional field: `"/stories/:id/upvote(.:format)"`, as
  `bin/rails routes` prints it; Rails 7.1+). EZLogs reads the route's `:id`-style params as ids, so a short random id
  (`/stories/m8bnnx/upvote`) no longer makes every record its own kind of action: one kind, one alert, whatever
  record it names. Only the pattern is sent, never a value from the request.

## [0.2.43] — 2026-12-21

### Security
- **A one-time code never leaves the app.** A table of one-time codes and links, by a word of its name
  (`verification`, `otp_codes`, `email_verifications`, `magic_links`) or a table of codes named for signing in
  (`login_codes`, `sms_codes`, `two_factor_codes`), is captured without its `value`, `code` or `identifier`
  column, whatever it is called there, judged by its table and its model's name, in row changes and bulk
  updates alike. Column names alone missed it: Better Auth keeps the emailed code in `value` and a reset
  token in `identifier`. A business table of codes (`discount_codes`) keeps its `code`. Same rule and word
  split (`OTPCode` is otp + code) as ezlogs-nextjs, the Supabase install and the EZLogs server.

## [0.2.42] — 2026-12-16

### Fixed
- **An app started as a daemon (`rails server -d`) now sends its activity.** `Process.daemon` forks the server after
  the app has loaded, past the hook the agent uses to start its sending thread again in a forked process, so the
  server captured every request and change and sent none, without an error. The first event a process buffers now
  starts the sending thread again when it was started once and is gone (never after the app stops it at exit).
- **No more Rails warning at boot that `:action_cable_channel` was loaded before application initialization.** The
  agent named Action Cable's channel class while the app booted, which loads it early (the next Rails, on its main
  branch today, warns about it). It now hooks channels when Rails loads that class.
- **A sign-in that creates a session row reads as "Signed in" whatever its person is called.** The agent never
  sends the sessions table (it holds the session's token, IP and browser); it marks the request signed in when the
  app's sign-in creates a session that belongs to someone. That someone had to be a `user_id`; a session that
  belongs to an identity (`belongs_to :identity`) left the sign-in unproven. A `user_id` still counts; so does a
  session that belongs to a person by any other name (a `belongs_to`, set, to a model with an `email` or
  `email_address` column). A guest's session that belongs only to a tenant or a device does not, unless that
  tenant or device has an email column of its own.
- **The install's example `actor_from_request` labels a Rails 8 user by `email_address`.** The authentication
  generator's User has `email_address`, not `email`; a user with no name made the example raise, and every request
  lost its actor. It now reads `email`, else `email_address`.

## [0.2.41] — 2026-12-15

### Fixed
- **On Rails 7.0 and 7.1, a rolled-back write no longer shows as done.** A row change made inside a transaction
  that then rolled back (a later step failed, `ActiveRecord::Rollback`, a rolled-back savepoint) was sent at once,
  so EZLogs said a record was created or changed when it never was. Rails 7.2 and later were already right. On 7.0
  and 7.1 the change now waits on the transaction the way a model's own `after_commit` does: sent when the
  outermost transaction commits, dropped on rollback. No callback is added to your models.
- **On Rails 7.2 and later, a committed write is no longer lost when one of your models' `after_commit`
  callbacks raises.** The agent waited with the transaction's `after_commit` block, which Rails skips when an
  earlier callback raises; the write had happened but was never sent, and the count of held changes never went
  down. Every Rails version now uses the same wait as above, which Rails still tells of the commit.
- **A connection lost during COMMIT no longer makes later writes go out at once.** Rails throws such a
  transaction away without saying whether it committed, so its waiting changes were never counted out; enough of
  those in one process (50,000) and every later change was sent at once, rolled back or not, until a restart. The
  count now follows the changes really still waiting.

### Changed
- **Every Ruby and Rails pair the README lists runs the agent's whole suite before a release** (Ruby 3.1 to 4.0,
  Rails 7.0 to 8.1). That is how the Rails 7.0 and 7.1 rollback above was found.

## [0.2.40] — 2026-12-14

### Fixed
- **A post is never saved twice.** When EZLogs saved a post but its reply arrived after the agent's timeout (a
  slow moment on the server), the agent sent the post again and EZLogs kept both copies: the same request, job and
  row changes twice. Each post now carries an id (`batch_id`, a random UUID made with the post), the same every
  time that post is sent, and EZLogs saves nothing from a copy it already has. Nothing about your app is in it.
  An optional field: older servers ignore it.

## [0.2.39] — 2026-12-11

### Added
- **EZLogs sees your deploys.** Each batch carries the running app's version, read once per process from
  `config.app_version`, else `EZLOGS_APP_VERSION`, else the commit your host sets (Kamal, Render, Heroku,
  Railway, Fly, Coolify) or a Capistrano `REVISION` file. When a new version first arrives, EZLogs knows the app
  was deployed: your AI can ask "what changed since the last deploy?" without giving a time. Nothing personal is
  sent; an app with no version sends none.

## [0.2.38] — 2026-12-09

### Added
- **A form field the app did not save is named.** When a write request succeeds, a field the form sent with a
  value that the app's own strong parameters (`permit` / `expect`) left out and the app never read itself
  (`params[:order][:coupon]`, `fetch`, `dig`, `key?`, `delete`, `slice`, ...) is named in
  `source_data.ignored_fields` (`["notes"]`) only when a record saved in the request has that column as text
  (string or text) and now holds none of the values sent (lines and surrounding spaces aside): the person's
  input is gone. Numbers, dates and booleans are never named (a value sent back in another format cannot be
  told from a lost edit). EZLogs reads "..., but the notes field was not
  saved". A field sent back unchanged (a read-only email, a hidden owner id, a JSON client sending the whole
  object) is never named. Names only, never a value (values are compared in the request's memory); at most
  10; never plumbing, stamps, nested `*_attributes` or a sensitive name. A request where the app takes or
  walks everything (`permit!`, `to_unsafe_h`, `each_pair`) reports nothing; fields read from
  `request.params` or the raw body cannot be seen. Read-only: `permit` returns the same object as before.
  An optional field: older servers ignore it.

## [0.2.37] — 2026-12-09

### Added
- **A crash that followed a refused save says the refusal too.** When the app's validation refused a save
  (`save` returned false) and the request then crashed (the form shown again raised), the crash stays the
  event's error and the refusal's messages ride beside it as `source_data.refused_reason` ("Last name can't be
  blank"): EZLogs reads "not saved (Last name can't be blank), then the app ran into an error in its own code".
  Only when nothing was written in the request; the same messages and the same filter as a refusal (never an
  excluded table's, a `:base` sentence, or a sensitive or personal field's). An optional field: older servers
  ignore it.

## [0.2.36] — 2026-12-08

### Changed
- **The test environment sends nothing.** Under `Rails.env.test?` the agent captures and sends nothing (no
  thread, no startup line): a test run's records (factory users, fake orders) are not the app's activity,
  and a project token present in the test environment mixed them with production's. Opt in with
  `config.capture_in_test = true` or `EZLOGS_CAPTURE_IN_TEST=1`.

### Fixed
- **A save that changed nothing sends nothing.** Rails runs `after_update` for a save whose values were all the
  same (no UPDATE ran); the agent sent it as an update (a page saving its unchanged settings on every load read
  "Updated profile"). Now an update with empty `saved_changes` is not sent.
- **A form refused by validation reads as refused, whatever the app answered.** A write that saved no row while
  the app's own validation refused a save (`save` returned false) is a refusal with the app's messages ("Last
  name can't be blank"): an Inertia or Turbo app redirects back to the form, an API answers 200 with its errors.
  A `valid?` check alone (a preview, a dry run) refuses nothing; an excluded table's messages and an app's own
  `:base` sentences (they can quote what was typed) are never sent.
- **The session store is never captured, under any name** (`ActiveRecord::SessionStore::Session` or the app's
  own), nor a schema-qualified excluded table; a job retried by Sidekiq or ActiveJob stays one action across
  its retries (an id from the job's own id when it carries none of ours, within the hour).
- **A time keeps its fraction of a second** (as the database stores it): two saves in one second (an `archived_at`
  set twice) never look unchanged.
- **A request ended by an exception Rails answers with a status sends that status** (its `rescue_responses`, the
  app's own config included: `ActiveRecord::RecordInvalid` 422, `RecordNotFound` 404). A validation that raised
  ("Validation failed: Name can't be blank") read as a crash without its reason; it now reads as refused, with it.
  An exception answered 500 is still sent without a status (a crash).
- **Install template:** people are labelled by their name, else their email (the install prompt's rule).
- **Action Cable: the app's actor hook runs once per connection**, not on every channel message (a busy
  channel, typing or cursors, ran it, often a database read, each time). A connection with no person yet is
  asked again on its next message.
- **Each event is encoded to JSON once**: sizing a post and sending it shared the work, which was done twice.

## [0.2.35] — 2026-12-07

Safe in any app, of any size: a load test and a full audit of the agent (docs/audits/agent_safety_2026-12.md
in the EZLogs repository).

### Fixed
- **About a quarter less time per captured request**: masking secrets runs one scan per value instead of a
  dozen, and name checks are remembered (what is masked is unchanged, proven on every vector).
- **Never quadratic in your thread**: `where(id: ids).delete_all` with thousands of ids (20,000 ids:
  seconds before, 26 ms now; at most 1,000 values sent) and bodies with thousands of keys masked alike
  (at most 500 keys per object).
- **The actor hook never changes your request**: after the response it sees a controller whose Warden
  readers (`current_user`, and `current_<scope>` for each Devise scope, also through `try`) answer only a
  user the request already knows (never authenticating, signing in, extending a session or throwing
  `:warden` into your response). Your own methods that read the user themselves (`current_account`, a
  `devise_group` reader, `user_signed_in?`) get the same answers while the hook runs.
- **One bad value never loses a flush**: an `Infinity` / `NaN` (Postgres `'infinity'`) is sent as text, and
  an event JSON can't encode is dropped alone.
- **Secrets and personal values**: masked inside list previews and at the start of long texts; logs never
  carry an exception's message while capturing or sending (a JSON parser quotes the body; messages remain
  only for a failure at boot, which carries no data of yours); unknown objects are never
  serialized as they are.
- **Bounded**: JSON bodies read up to 64 KB; at most 50,000 changes wait on transactions per process; outside
  calls capped per action as they are made; app name methods called for the first 50 rows of an action only.
- **Exit**: an error that is not a StandardError (a test's WebMock refusal) never becomes the exit status nor
  stops the flush thread; a Resque child (a process forked from the worker, which ends with `exit!`) sends
  its job's events when the job ends.
- **Logs**: a repeated warning or error is written once a minute with a count.
- **Hosts**: learned from requests only behind Rails' host authorization; `config.hosts` counts as your own.
- A bulk statement's row count goes on its own event; async interrupts (Timeout, Rack::Timeout, Sidekiq
  shutdown) pass through untouched.

### Changed
- Requires `railties >= 7.0` (as the README said).

## [0.2.34] — 2026-12-07

### Changed
- **X-Correlation-ID goes only to your own services.** It was stamped on every outgoing call made during a request or job, third parties included (Stripe, OpenAI, AWS). It was an opaque id and carried no data, but a strict API that refuses or signs unknown headers could reject the call. Now it goes only to your internal network (localhost, private addresses, Docker and Kubernetes service names, `*.internal`, `*.local`), the hosts your app answers on and their subdomains (seen on its requests, and the host in your routes' and mailer's `default_url_options`, so a Sidekiq worker or a rake task knows them too), and the hosts you list in the new `config.correlation_hosts` (`"api.example.com"`, `"*.example.com"`). Calls to anyone else are still recorded as steps, without the header. `propagate_correlation = false` still turns it off. Same rule as ezlogs-nextjs 0.4.30.
- **Action needed only if** one of your services calls another of yours on a domain that is neither internal, nor a host this app answers on (or its subdomain), nor the host in your routes' or mailer's `default_url_options`: list it in `config.correlation_hosts`, or those calls start a new action instead of joining the one that made them.

## [0.2.33] — 2026-12-03

### Changed
- **The startup line shows a server key the way it shows any EZLogs key.** New installs use a server key (`ezlsrv_…`): it can only send to EZLogs, never read. The line now reads `capturing → app.ezlogs.io (key ezlsrv_abcdefgh…)`, the key's kind prefix and its first 8 characters, as for an `ezl_` key; before, a server key showed no hint. Nothing else changes; any key keeps working.

## [0.2.32] — 2026-12-01

### Fixed
- **A bulk update of an enum says the enum's name, not its number.** `update_all(status: :closed)` and `where(status: :open)` reach the database as the enum's stored value, so the event said `"status" => 3` and the activity read "Marked 2 tickets as 3". The model's own enum (`defined_enums`) now names the value ("closed", "open") in a bulk statement's SET, and in its WHERE when the filter names no other table (a join or subquery may bind another table's column of the same name), as a saved record's change already reads. A value the enum does not know, a string-backed enum and a column without an enum are sent unchanged.

### Added
- **The GraphQL field an operation calls (`graphql_field`).** Beside the operation name the client chose (`AssignToMe`), the one root field of the selected operation (`assignTicket`): the API's own name for what was done. Sent only when the operation is the only or the named one and calls exactly one field; aliases name the field they stand for, `__typename` is not one. Same rule and shared test vectors as ezlogs-nextjs 0.4.28. Optional field; nothing to configure.

## [0.2.31] — 2026-12-01

### Security
- **A generated token sent under a plain name is hidden.** An invitation link's token posted as `invitation` (`"779b08a5…"`, 64 hex digits) was sent as is: only names that say "token" were hidden, and the shape rule saw only mixed-case tokens. Request params and GraphQL variables now hide any value shaped like a generated token (16+ characters with lower case, upper case and a digit, or 32+ hex digits), whatever its name. A value under an id key (`invitation_id`, `userId`) and a positional argument (`arg0`) stay, as the server and ezlogs-nextjs keep them.

### Added
- **A sign-in that writes a session row reads "Signed in".** Rails 8's authentication generator, and any app that keeps one row per sign-in, signs people in by creating a row of its `sessions` table, which the agent never sends (it holds the session's token, IP and browser). The request is now marked `signed_in`, as a Devise sign-in already is; nothing from the row is sent. The session store's own rows (no `user_id`) do not count.

### Changed
- **The browser's own PWA requests are left out.** Rails' PWA routes (`/manifest`, `/service-worker`, served by `Rails::PwaController`) are fetched by the browser on every page; each showed as "Viewed manifest". A route of the app's own named `/manifest` is still recorded.
- **The generated initializer's "who did it" example reads `Current.user` too** (Rails 8's authentication generator), beside `current_user` (Devise, Clearance).

## [0.2.30] — 2026-11-30

### Added
- **An outside call says which job run made it.** Each run of a job (Sidekiq, ActiveJob) gets a random id (`run_id`, 16 hex characters, no meaning). It is sent on that run's job event and on every outside call and email made inside it, so EZLogs shows each call under the job that made it: "ran 'Sync telco' · fetch subscriptions: read data from telcopartner.se 3 times". The link comes from the run itself, not from timing, so two runs at the same moment stay apart. A call made by the request itself carries none.
- **A call to a private host says what it is, never its name.** The host of a call to `localhost:4318`, `10.0.3.7`, `billing` or `jsmith.local` was never sent, and the call read "a service". It is still never sent. The call now carries `host_kind: "internal"` and the port, and reads "an internal service". A call to a public IP address carries `host_kind: "address"`, with no port. Optional fields; nothing to configure.

## [0.2.29] — 2026-11-29

### Security
- **A generated token handed to a job by position is masked.** Keys decide what is secret, and a positional argument has none: Chatwoot's broadcast job takes its users' pub/sub tokens (`"Qw3rTy7UioP9aSdF2gHjK4lZ"`, enough to follow their live events) as a plain list. A string of 16+ characters of a token alphabet (`A-Za-z0-9_-`) with a lowercase letter, an uppercase letter and a digit becomes `[FILTERED]`, at any depth of a job's arguments, except under an id key (`id`, `*_id`, `*Id`, `*_ids`). GlobalIDs, times, event names, UUIDs, hex ids and numbers never match. Same rule in ezlogs-nextjs 0.4.24 and at the server's ingest (shared vectors `job_tokens`).

### Fixed
- **The install generator's help link works:** it pointed at docs.ezlogs.io, which does not exist; it now points at the README.
- **The app's own telemetry exports are no longer steps.** OpenTelemetry (OTLP `POST /v1/traces`, `/v1/metrics`, `/v1/logs`), Sentry (`/api/<project>/envelope/`, `/store/`) and Datadog trace agent (`/v0.N/traces`) exports made from inside a request were recorded as outside calls; with no collector running they read as a failed call on every request. They are left out by their path when sent (POST or PUT; a GET of a vendor's `/v1/logs` stays a step); the app's own calls are unchanged.

## [0.2.28] — 2026-11-28

### Fixed
- **An increment in a bulk update is never read as the value set.** For `update_counters` / `increment_counter` (`SET "count" = COALESCE("count", 0) + $1`) the agent sent the bind (`1`) as if the column had been set to it, and a second bind in the same expression shifted every later column's and the WHERE's values. An expression around binds now keeps its shape and skips its binds; only a bare `$1` takes a bind's value.

## [0.2.27] — 2026-11-28

### Security
- **What your app hides from its logs is hidden here too.** Request params and GraphQL variables now go through your app's own `filter_parameters` (Rails' `config/initializers/filter_parameter_logging.rb`), on top of the agent's own list: a two-factor `code`, `:email`, `:otp`, or any name you added is sent as `[FILTERED]`. Before, the agent's attempt to read Rails' filtered params never ran (it looked for a request object Rails does not keep in the env), so only the agent's own list applied. What this costs, on purpose: when your app filters `:email` (the Rails 7+ default), a refused sign-in no longer names the email that was typed.

### Fixed
- **Pages opened from a prefetch are recorded.** Turbo 8 prefetches a link when the pointer rests on it, and on the click it shows that very response without asking your app again: the prefetch was the visit's only request, so most page visits in a Turbo app were missing. A prefetch is now sent with `prefetch: true` (only for someone signed in), and every request with `referer`, the path of the page of your app it came from (never its query, never another site's). EZLogs shows a prefetched page as visited only once the person's next request comes from it; a link only hovered is never shown. Optional fields; nothing to configure.
- **A sign-in done by your app's own `sign_in` is recorded.** `signed_in: true` now also marks a request in which your app called Devise's `sign_in` (after a two-factor code, an OmniAuth callback, a magic link), so EZLogs reads "Signed in" instead of "Updated 1 user". A session read, a stateless sign-in (an API token, `store: false`) and a remembered session resumed by its cookie (Devise rememberable) are never a sign-in.

## [0.2.26] — 2026-11-27

### Changed
- **A password change is shown, never its hash.** When a stored password hash changes (Devise `encrypted_password`, `has_secure_password`'s `password_digest` or `<name>_password_digest`, `hashed_password`, `password_hash`), the row change carries one fact, `password` with both values `[FILTERED]`, so EZLogs reads "changed the password". Before, the change was dropped entirely and a password reset read as an empty update. The hash itself is still never sent. Same rule as ezlogs-nextjs 0.4.20 and the Supabase install's `pw_changed`.
- **A GraphQL endpoint reads as `/graphql`.** In an outbound call's path pattern, `graphql` is a kept API word where a collection sits (`/graphql`, `/api/v2/graphql`), instead of `/:id`. Same table as the server and ezlogs-nextjs.

## [0.2.25] — 2026-11-27

### Fixed
- **A job run inside an excluded job is excluded with it.** A job in `excluded_job_classes` that runs another job inline (`perform_now`, the inline adapter, `Sidekiq::Testing.inline!`) no longer sends that job as an action of its own. Before, a scheduler excluded for being housekeeping still filled the log with the job it ran every few minutes. The same job run on its own is captured as before, and a job an excluded request runs is still its own action.

## [0.2.24] — 2026-11-26

### Privacy
- **Phone numbers, addresses, birth dates, IP addresses and identity-document numbers never leave your app.** (The IP address of each request still reaches the EZLogs server, which drops it on arrival: it is never stored.) A change to one is still sent, without its values, so EZLogs reads "Ana changed her phone" (or "set", "removed"), never the number. The same rule runs on the EZLogs server (which now masks these on arrival from every agent version), in ezlogs-nextjs and in the Supabase install, checked against one shared list of column names (`spec/fixtures/personal_key_vectors.json`). `EzLogsAgent::PersonalFields` decides:
  - **By name:** a key with the word `phone`, `telephone`, `mobile` (alone or as a number), `fax`, `msisdn`, `address` (not `email_address`), `addr`, `street`, `line1`…, `house_number`, `postcode` / `postal_code` / `zip` / `zip_code`, `birth` / `birthday` / `born` / `dob`, `passport`, `ip` / `ips` / `ipv4` / `ipv6` / `remote_addr` / `forwarded_for`, `latitude` / `longitude` / `lat` / `lng`, or a tax, VAT, national, ID-card, document, fiscal or driver's licence number. Not a key that ends in `id`, `ids`, `uuid`, `type`, `kind`, `count`, `at`, `status`, `state`, `verified` or `confirmed` (`address_id`, `phone_confirmed_at`, `phone_status` stay), nor one naming an email (unless a phone shares it: `email_or_phone`).
  - **By model:** a model or table that is a list of phones, addresses or IPs (`PhoneNumber`, `Customer::Address`, `user_addresses`) has its value columns treated the same way (its `number` is the phone), and its rows are never named by their values.
  - **Where:** row changes and new rows (`changes`, `initial_attributes`), bulk `update_all` SET values and WHERE binds, request params and GraphQL variables at any depth, and job arguments; a phone written with its country code (`+40 721 000 333`) or an IP address passed to a job by position is masked too. `display_name_for` never reads a personal column.
  - **Inside values:** a personal key inside any other value (a json column, a job argument's hash) is masked too, at every depth.
  - **Values:** replaced by `[FILTERED]`; `nil`, blank strings and booleans are kept (`phone_verified: true`, "removed the phone").
  What this costs, on purpose: a business's own address or phone (a venue's street) is hidden too, since the rule reads names, not intent; searching EZLogs for a phone number finds nothing. Leave out more with `excluded_graphql_variable_keys` (any key name, everywhere) or `excluded_tables`; there is no switch to send these values.

## [0.2.23] — 2026-11-25

### Security
- **More credential names are never sent.** Params, job arguments and row changes now also treat as secret any key containing `jwt`, `webhook_url` (a Slack or Discord webhook), `connection_string`, `database_url`, `access_key`, `auth_key`, `session_key`, `license_key`, `encryption_key`, `ssh_key`, `master_key`, `mnemonic`, `seed_phrase`, `auth_code`, `reset_code`, `invite_code`, `magic_link`, and `dsn` as a whole word. Same list as ezlogs-nextjs 0.4.17, `ez_logs_supabase` 1.5.5 and the EZLogs server.

## [0.2.22] — 2026-11-23

### Security
- **Secrets written inside values are masked by their shape before they are sent.** Sensitive key names were filtered, but a secret inside a string under an ordinary key was sent as is: a job argument like `substitution_data.activation_link` carrying `https://app.example/first_password/edit?reset_password_token=…`, or Devise's reset token passed to `reset_password_instructions`, reached EZLogs verbatim. Every string and key of every event (request params, job arguments, row changes and attributes, display names, error messages) now passes one value-shape masker (`Sanitizer.scrub_text`; job arguments also `Sanitizer.mask_secret_call_args`). Same rules as ezlogs-nextjs 0.4.16 and the EZLogs server, checked against one shared table of test cases; every rule is linear (1 MB adversarial inputs in the specs):
  - **URLs:** a URL (`scheme://…`, alone or inside a text, also URL-encoded as `https%3A%2F%2F…`) keeps its scheme, host and path; its `user:pass@` and everything from `?` or `#` (or `%3F`, `%23`) are removed. A value that is a path on its own (`/first_password/edit?reset_password_token=…`, `//cdn/x.png?sig=…`) loses its query and fragment too. Inside such a URL or path, a segment that looks generated (16+ characters with a lowercase letter, an uppercase letter and a digit, never a file name with a `.`: Slack and Discord webhook tokens, `/reset/<token>`) and a Telegram `bot<digits>:<token>` segment become `[FILTERED]`. The event's own request or outbound `path` keeps its segments (its query and card numbers still go): titles read the ids there.
  - **Known shapes:** JWTs, private keys, Stripe / Stripe webhook / OpenAI-style (`sk-` with a digit) / GitHub / Slack / AWS keys, and any 15-16 digit number that passes the Luhn check (card numbers, wherever they sit) become `[FILTERED]`.
  - **Bearer / Basic:** the word after `Bearer` is masked when it has a digit or symbol, a lowercase-then-uppercase pair (base64) or 16+ characters; after `Basic`, the same with 8+ characters.
  - **Mailer jobs:** in an ActionMailer job (mailer class, method, then `deliver_now` / `deliver_later`) whose method has a secret word (`reset_password_instructions`, `confirmation_instructions`, `unlock_instructions`, `invitation_instructions`, …), every positional string is masked except method names, GlobalIDs, numbers and UUIDs, so the token Devise passes is never sent. Any other job's arguments are left to the rules above (`["card_declined", "Order 42 for Alice"]` stays).
  - Keys are checked the same way (two keys masked alike both stay: `[FILTERED]`, `[FILTERED] 2`), and anything nested deeper than 8 levels is sent as `[Object]`. Error messages are cut to 4 KB like every other string.
  What this costs, on purpose: a URL's query and fragment are dropped even when they are ordinary data (`youtube.com/watch?v=…` reads as `youtube.com/watch`); any 15-16 digit number that passes Luhn is masked, so are some order ids and IMEIs; a slug, username or random id of 16+ characters with mixed case and digits inside a link in a value (a nanoid, `github.com/JohnDoe2024Developer`) is masked; file names are not. Not masked: a token in the request's own route path (`GET /reset/<token>`), a known limit until the agents send the route pattern; a link without `scheme://` inside a sentence (`see /reset?token=…`), a text that is not a URL (`reset_password_token=abc`; its key is still filtered by name), and a short lowercase or letters-only word after `Bearer` / `Basic` (`Bearer of bad news`, `Basic Monthly`, `Basic 2`; this also lets through a real but unusual credential such as `Bearer abcdef`).

### Fixed
- **A sign-out done with GET is recorded.** A `GET /users/sign_out` (Devise `sign_out_via: :get`) or a `/logout` link was dropped with the sign-in pages. Only loading a sign-in or password page (GET, HEAD) is left out now; a sign-out is recorded whatever its method. When Warden signs someone out on a sign-out route, the request carries `signed_out: true` (an optional field), so EZLogs reads "Signed out" for a GET too, even when Turbo prefetched the link (a prefetched page is otherwise not recorded).
- **A job enqueued from a console line, rake task or `rails runner` script joins that action**, as a job enqueued in a request does: an `after_commit` callback of a record the script updated no longer shows as a separate System action. Jobs read the same correlation id as the run's database changes. An action holds at most 100 such jobs: a backfill enqueuing thousands moves on to a new action (same name) every 100 jobs, as a run longer than 10 minutes moves on every 10 minutes.
- **The initializer's actor example names only a signed-in, saved user.** An app whose `current_user` returns a guest object when nobody is signed in (id 0, never saved) saw that guest as the actor of anonymous requests and failed sign-ins. The generated example (and the README, QUICKSTART and CONFIGURATION examples) now return `nil` for a user that is not `persisted?`. Existing initializers are not changed: add the same line to yours if your app has such a guest.

### Changed
- **An outside call's path keeps `api` and a version wherever they sit.** `/api/v2/models` arrived as `/:id/:id/:id` (a version was kept only as the first segment); now `/api/v2/models`. Unknown words are still hidden (`/api/v2/retail/models` → `/api/v2/:id/:id`). Same rule and the same test table as the EZLogs server and ezlogs-nextjs.

## [0.2.21] — 2026-11-23

### Fixed
- **Outside calls made with Excon no longer warn, or raise.** The Excon middleware now declares that it adds no request options (`valid_parameter_keys`), as Excon's middleware contract asks. Before, Excon printed "does not define #valid_parameter_keys" on every request, and an app that runs `Excon.set_raise_on_warnings!(true)` saw every Excon call fail.

## [0.2.20] — 2026-11-23

Also carries everything listed under 0.2.19, which was never released on its own.

### Fixed
- **A bulk write's filter never exposes a value after one ending in a backslash.** On PostgreSQL, Rails writes `'C:\'` with a bare backslash before its closing quote; the masking read that as an escaped quote, so the next value in the filter (`email = '…'`) was sent unmasked. Such a statement is now sent as unreadable: no filter, no values.

### Changed
- **Dev-only endpoints are left out by default.** `/hotwire-livereload`, `/rails/info`, `/rails/mailers` and `/__better_errors/*` (reload channels and development pages, never a user action), each with its sub-paths and whole path segments only (`/rails/information` stays recorded), are in the default excluded paths, so a development app no longer records them.

## [0.2.19] — 2026-11-22 (not released; shipped in 0.2.20)

### Fixed
- **An outside call with invalid UTF-8 in its path is still recorded.** Such a path used to raise while it was turned into a pattern, and the call was silently left out (the app's call itself was never affected). The path now ends at the first invalid byte, as it does at a query string.

## [0.2.18] — 2026-11-22

### Changed
- **An outside call's path says what it did, still never a name.** The path is kept by REST structure, deny by default: an API version; a common collection name or a generic API noun (`token`, `link`, `item`, `checkout`, …) only where a collection sits (first, after an id, after a kept noun); a generic API verb (`create`, `exchange`, `refund`, …) only as the last segment and only after an id that follows a collection or after an API noun. Right after a collection, or after a hidden segment, comes an id's or a name's place, so a name never passes (`/users/james/orders` → `/users/:id/orders`, `/users/chat` → `/users/:id`, `/transactions/sync` → `/transactions/:id`). `/link/token/create` and `/v1/checkout/sessions` now arrive as they are and `/v1/charges/ch_1/refund` as `/v1/charges/:id/refund`, so EZLogs reads "Created a link token at plaid.com" instead of "Called plaid.com". Same rule as the EZLogs server and the other agent.

## [0.2.17] — 2026-11-22

### Fixed
- **No project token, nothing in the way.** With an invalid configuration (most often no `EZLOGS_PROJECT_TOKEN` in development or test), jobs and database capture were already skipped, but the HTTP middleware still captured every request into a buffer that nothing sent: it filled to 10,000 events in memory and logged "Buffer full" on every request. The middleware now only passes requests through until the configuration is valid.

## [0.2.16] — 2026-11-22

### Added
- **A successful sign-in reads "Signed in" (Devise / Warden).** Warden's `after_authentication` (a strategy or the app's `sign_in` authenticated someone; never a session fetch) marks the request, sent as `signed_in: true` (an optional field). EZLogs takes it as proof, so an app without Devise `trackable` and without a session table no longer reads "Submitted sign-in". Only a flag is set: nothing runs, nothing is added to the request's time.

## [0.2.15] — 2026-11-22

### Fixed
- **A Sidekiq job's retries stay one action, for real.** 0.2.14 kept the id in the running job's hash, but Sidekiq retries the job from its original JSON, so the id was lost. A job enqueued outside any action (a console, a task, a scheduler) now gets its own correlation id when it is enqueued, in its payload, which every retry carries. A job enqueued in a request still joins that request's action; a console line's or task's own id is still never carried.

## [0.2.14] — 2026-11-22

### Fixed
- **A Sidekiq job's retries stay one action.** A job enqueued outside a request (a console, a task, another job) got a new correlation id on every run, so one failing job read as one failed action per attempt. The id made on its first run is now kept in the job's payload, which Sidekiq pushes again for a retry; EZLogs reads "tried to charge card 3 times but it failed". A retry more than an hour later is its own action, as before.

## [0.2.13] — 2026-11-22

### Fixed
- **A sign-out names the person who signed out (Devise / Warden).** The actor is read at the end of a request, when a sign-out has already cleared it. The agent now remembers the user Warden passes to `before_logout` (no fetch, no app code run at that moment) and, only when the end-of-request read finds no one, asks your `actor_from_request` hook once more with `current_user` answering that user. Only for a sign-out the person asked for (a sessions controller's destroy, a sign-out / log-out route; a logout Warden forces in another request names no one), and `current_user` answers only for the default scope. The sign-out itself is unchanged and nothing is added to its time.

## [0.2.12] — 2026-11-22

### Fixed
- **A write the app refused with an alert reads as refused, not done.** A POST, PUT, PATCH or DELETE that redirects, wrote no row and leaves `flash[:alert]` or `flash[:error]` for the next page (the Rails and Devise convention for "that didn't work": a refund not issued, a review rejected) is now a failure, with the alert's text (up to 200 characters) as its reason. Only an alert set by that request counts, never one carried over from the page before; a notice, a write that saved rows, a GET or a non-redirect stay successes. The flash is only read, never changed. A write made only through raw SQL (`connection.execute`) or in another thread isn't seen as a write, so such a request with an alert reads as refused.

## [0.2.11] — 2026-11-21

### Fixed
- **A value written into a bulk write's SQL is never sent:** `Review.where("body LIKE '%x%'").delete_all` or `where("email = ?", email).update_all(...)` (Rails puts the value into the SQL) sent the filter with the value in it. Every string value written into the filter is now sent as `'[redacted]'` (numbers, such as ids, are kept); values passed as binds, and the new values of `update_all`, are masked by column, as before. A keyword, comma or `?` inside a quoted value no longer splits the statement.
- **A rolled-back write no longer reads as done (Rails 7.2 and later).** Row changes, bulk writes and the writes below wait on their transaction (Rails' own `after_commit` for it) and are dropped when it rolls back: a failed step later in the transaction, `ActiveRecord::Rollback`, a rolled-back savepoint. Nothing is kept on the records and no callback is added to your models; past 10,000 waiting changes in one transaction the rest go out at once. Older Rails sends them at once, as before.
- **A request Devise stopped for a sign-in (`throw :warden`) reads as a failure** ("sign-in required", 401), and so does a request ended by an exception outside `StandardError` (a request timeout). The throw and the exception reach the app exactly as before.
- **Two ActiveJob runs of one class in an action stay two:** each job's `job_id` and retry number are sent, so one job's failure is never hidden by another's success.
- **Writes that skip callbacks are recorded:** `update_column` and `update_columns` (with what changed) and `record.delete` (as a deletion).
- **Schema-per-tenant and sharded apps keep tenants apart:** a record's id carries its tenant (`acme:5`) on a shard other than the model's default shard, or under an Apartment schema tenant (PostgreSQL schemas; never for Apartment's excluded models or a schema-qualified table, which every tenant shares; a database-per-tenant setup keeps plain ids, since reading its tenant would cost a query per row). Row changes, jobs and requests use the same rule. An app that uses neither keeps its ids unchanged.
- Works with `ActiveRecord.permanent_connection_checkout = :disallowed` (the model's connection is used through `with_connection`).
- **Signing in, signing out and resetting a password are recorded.** Only loading those pages (GET, HEAD) is left out, as in ezlogs-nextjs, and only whole path segments match, so `/sessions/42/book` or `/admin/users/5/login_as` are no longer hidden.
- **GraphQL is read wherever the app mounts it** (`/api/graphql`, `/api/v1/graphql`), not only at `/graphql`: its operation name, and errors returned with status 200 as failures.
- **An inbound email (Action Mailbox) is recorded without the email:** its request params (the whole raw message) are never sent.
- **A bulk write names the exact model** Active Record named the query after, so single-table inheritance and two models on one table read right.
- **Outside calls through Typhoeus and Excon** are recorded as steps too (beside Net::HTTP, which Faraday uses by default, and http.rb), with the same rules: domain, method, path pattern, status, time.
- **An excluded job sends nothing,** its database writes included (as an excluded path): they were stored with no action and never shown.
- **Action Cable channel actions are actions.** Their writes ran outside any request and were stored but never shown; each channel action is now one action, named by the connection's person (your `actor_from_request`, called with the connection's request).
- **Solid Queue recurring tasks given as a `command:`** are captured (they run inside `SolidQueue::RecurringJob`, which was left out), so their writes form an action.
- **The same secret names as every EZLogs agent:** `passcode`, `cardnumber`, and (new everywhere) one-time and recovery codes (`verification_code`, `recovery_code`, `backup_code`, `one_time_code`, `login_code`) and the word `jti`.
- **A busy moment is never lost whole.** Events go out in posts of at most about 1 MB (the server refuses a post over 5 MB, and with it every event inside), strings over 4 KB are cut with a note of their length (a long text column, a raw email), and a post the server refuses (4xx other than 408 and 429) is not sent again.
- **A job run more than an hour after its action started is its own action** (a job delayed by days, a late retry), never part of one dated days earlier.
- **A page loaded only in case it is opened is no longer a visit.** Turbo 8 prefetches a link when the pointer rests on it (`X-Sec-Purpose: prefetch`), and browsers prefetch or prerender (`Sec-Purpose`, `Purpose`): those GET and HEAD requests record no request. Writes they make, if any, are still recorded. ezlogs-nextjs already skips them.

## [0.2.10] — 2026-11-21

### Changed
- **Records are named the same way in every EZLogs agent.** Without `display_name_for`, a record is named by its `name`, `title`, `number`, then (new) `label` or `<model>_number` (`invoice_number`), the same chain as ezlogs-nextjs and the Supabase install. A record with none shows by its short id (`#42`, `#b38a…a236`).
- Docs and the generated initializer no longer suggest an email as a record's name: names show on shared links.

## [0.2.9] — 2026-11-21

### Changed
- **Outside calls keep less of the path.** The first path segment is kept only when it is on a fixed list of about 100 common API collection names (`charges`, `customers`, `messages`, `payment_intents`, …). Before, any lowercase word that looked plural passed, so a name ending in "s" (`/charles`) could leave the app. Anything else is now `:id`, and the action page reads "Called example.com".

## [0.2.8] — 2026-11-21

### Added
- **Calls to outside services show up.** An HTTP call your app makes (Net::HTTP, so Faraday's default adapter, HTTParty, RestClient, the Stripe and Anthropic gems; and the `http` gem) and an email ActionMailer delivers (SMTP or an API) are recorded as steps of the action that made them, named on the action page ("Created a checkout session at stripe.com", "Sent the “feedback received” email via resend.com"). A failed one ("…, but the call to slack.com failed") makes the action partly failed and gives its reason.
  - Sent: host, method, the path as a pattern (anything that isn't a plain word becomes `:id`), status and time; for an email, its mailer and action. Never a body, a query string, a header, a recipient or a subject.
  - Never outside a request, job or console line, never to EZLogs itself. At most 50 calls per action.
  - New options: `config.capture_outbound` (default `true`) and `config.excluded_hosts` (default `[]`).
  - Cost, measured: about 3 µs per call over the correlation header the agent already adds (local kept-alive connection, median of 10,000 calls; memory constant). The call's response body is never read and its error is re-raised untouched. A streamed response is timed to its headers.
- Needs the EZLogs server from 2026-11-21, which accepts `outbound_call` events.

### Changed
- `config.propagate_correlation = false` now only stops the `X-Correlation-ID` header; the hook stays installed while `capture_outbound` is on.

## [0.2.7] — 2026-11-19

### Changed
- **More secret names are hidden.** `pin`, `otp`, `totp`, `iban`, `mfa` and `passphrase` are matched as whole words (so `pin_code` and `mdmUnlockPin`, never `shipping`), the same list as the Next.js agent. camelCase and dashed names match like their snake_case form: `apiKey`, `api-key`, `creditCard`, `cardNumber` are hidden (they were not).

## [0.2.6] — 2026-11-18

### Added
- **Changes made by hand or on a schedule show up.** A database change made outside any request or job (in `rails console`, a rake task, a `rails runner` script, so also cron) had no correlation id: it never formed an action and never showed anywhere. Now each console line that changes data, each rake task and each runner script is one action, named after what ran it: "Rails console (deploy)" (the OS account from `USER`), "rake orders:backfill", "rails runner" (an actor of kind `system` on its database events). Works with IRB and Pry (pry-rails). Inside a request or a job nothing changes. A run longer than 10 minutes continues as a new action with the same name every 10 minutes. A job enqueued there, or captured as a job when run there, is its own action (a task enqueuing thousands of jobs never becomes one huge action; a job EZLogs does not capture joins the run); outgoing HTTP calls carry the run's id as `X-Correlation-ID`, as from a request. Rake tasks that run a job worker (`jobs:work`, `resque:work`, `solid_queue:start`, `good_job:start`, …) are left alone; add your own with the new `config.excluded_rake_tasks`, or turn the whole grouping off with the new `config.capture_commands = false`. Each rake prerequisite is its own action. Work on other threads is not grouped.

### Changed
- **Excluded paths drop only orphan events.** Inside a request on an excluded path, only events with no correlation id are dropped now (0.2.5 dropped everything the request's thread emitted). A job run there (`perform_now`) has its own correlation id and keeps its events.

### Fixed
- A job whose capture was skipped (capture off, excluded class, the Sidekiq adapter) and that raised emitted a failure event with no correlation id. It no longer does.
- A job run inline (Sidekiq::Testing, `perform_now`, a skipped job) no longer clears the correlation of the request or console line that ran it.

## [0.2.5] — 2026-11-18

### Fixed
- **Excluded paths exclude what happens inside them.** A request on an `excluded_paths` path (or a built-in one such as `/health*`) was not captured, but the database writes, bulk operations and job enqueues it made still were, with no correlation id. They could never join an action, so they never showed anywhere and still took up storage. Now, with HTTP capture on, nothing the request's thread emits while it runs is sent, inline jobs included. Jobs it enqueues to a queue are still captured when they run, as their own actions. Not covered: work on other threads, and writes made while a streamed body is sent.

## [0.2.4] — 2026-11-18

### Added
- **Actions across services.** Outgoing `Net::HTTP` calls (also Faraday's default adapter, HTTParty, RestClient) and `http` gem (http.rb) calls carry the current correlation id as `X-Correlation-ID`, and an incoming request adopts it when it is the agents' own format and recent (same rule as `ezlogs-nextjs`). A Rails app calling another Rails or Next.js app with an agent (or the other way) now reads as one action. Never over a header the app set, never to the EZLogs server. The header is removed from the request object after the call. Off with `config.propagate_correlation = false` (also for test suites whose VCR cassettes match on all headers).

### Fixed
- **A refused save is a failure.** A create that renders its `new` view (an update its `edit` view) with status 200 and writes no row showed the form again (older apps, or `render :new` without a status). It was reported as a success; it is now a failure ("Not saved: the form was shown again"), proven from the template actually rendered.
- Sidekiq retries are numbered right. Sidekiq sets `retry_count` to 0 on the first failure, so the first retry was reported as no retry and every later one one too low. `retry_count` now means earlier failed attempts (absent on a first run), as in the Next.js agent.

### Changed
- Clearer config errors: a missing key says to set `EZLOGS_API_KEY` in the environment (not to paste it into the initializer); an empty `server_url` says to remove the line to use the default.

## [0.2.3] — 2026-11-17

### Changed
- **`server_url` is optional.** It defaults to `ENV["EZLOGS_SERVER_URL"]` if set, otherwise `https://app.ezlogs.io`, so the API key (`project_token`) is the only required setting. An explicit `config.server_url` still wins, and the URL is still validated. The generated initializer now shows `server_url` as a commented-out override. Existing initializers that set `server_url` keep working unchanged.
- An empty `EZLOGS_SERVER_URL` counts as unset. Setting `config.server_url = nil` (or `""`) explicitly still turns capture off, as before. If you run your own EZLogs server, set `EZLOGS_SERVER_URL` (or `config.server_url`): without it the agent now sends to app.ezlogs.io.

## [0.2.2] — 2026-11-17

### Added
- **Startup line.** Each process logs one line, whatever the agent's `log_level` (visible unless Rails' own log level is above `info`), so you can check the install: `[EzLogsAgent] capturing → app.ezlogs.io (key ezl_a1b2c3d4…)`. The key is shown as Settings → API Keys shows it (`ezl_` + first 8 characters); other token shapes get no hint. With config missing it logs `[EzLogsAgent] not capturing: project_token missing`. Silent in the test env. In development it is in `log/development.log`.

### Fixed
- **Events lost at process exit.** `FlushScheduler.stop` (run from `at_exit`) now sends what is still buffered: one attempt, no retries, 1 s HTTP timeouts and a 3 s hard cap. Before, the last up-to-3 s of events (the `send_interval` default) were dropped whenever a process exited: always for `rails runner` / rake tasks, and on every Puma/Sidekiq restart. It also runs when the flush thread had crashed. Shutdown may take up to ~3–5 s longer when events are pending and the server is slow or unreachable.
- **Forked children no longer resend the parent's events.** The buffer inherited across `fork` (Puma cluster workers, etc.) is cleared in the child; the parent still sends it.

### Changed
- **`project_token` is required.** A missing token is now a configuration error and the agent stays off. Before, it was a warning: the agent ran and every batch was rejected with 401. Set the token in `config/initializers/ez_logs_agent.rb`: it is checked once at boot, so a token set later in `after_initialize` or `to_prepare` is not seen.

## [0.2.1] — 2026-06-05

### Fixed
- **Bulk-op row counts on Postgres.** The PG adapter does not populate
  `payload[:row_count]` for plain `DELETE`/`UPDATE` notifications, so
  the first 0.2.0 builds shipped `row_count: 0` for the cases that
  matter most. `BulkDatabaseCapturer` now prepends a tiny shim onto
  `ActiveRecord::Relation#delete_all` / `#update_all` that stashes the
  returned row count and back-fills it onto the just-pushed event via
  `Buffer.peek_last`. No change to the wire shape — `row_count` now
  carries the real number.
- **Model resolution in Rails dev mode.** `ActiveRecord::Base.descendants`
  only sees eager-loaded models. The resolver now falls through to
  `safe_constantize` of the classified table name and verifies the
  reconstructed class actually owns that table, so bulk ops on
  lazy-autoloaded models in dev / test no longer silently drop.
- **Rails Query Log Tags noise in `where_template`.** The parser now
  strips `/*application='X',action='Y'*/` comments before extracting
  the WHERE clause, so the humanized filter line on the server reads
  cleanly instead of leaking the framework's instrumentation tags.

### Changed
- **Framework-rewrite filter narrowed.** The 0.2.0 filter that swallowed
  Rails-generated `SET col = NULL` writes was too aggressive — it also
  hid deliberate "null this column out" operations the customer wrote.
  The filter now only drops `COALESCE`-shaped counter bumps and
  empty-`SET` shells; honest `SET col = NULL` writes are captured and
  render as "Cleared col" on the timeline.
- **Hot-path performance.** `capture_jobs`, `capture_database`, the
  excluded-tables / excluded-job-classes / display-name maps, and the
  user-extended sensitive-key patterns are now memoized at install
  time across `ActiveJobCapturer`, `DatabaseCapturer`,
  `BulkDatabaseCapturer`, and `SensitivePatterns`. The
  `sql.active_record` subscriber is also tuned: 5-arity block to avoid
  splat allocation, cheap `end_with?` name-prefilter ahead of any
  parsing, and an early bail before `safe_constantize`. Bulk capture
  overhead measured below the noise floor on a 10 ms reference query.

## [0.2.0] — 2026-06-05

### Added
- **Bulk database operations are now captured.** Adds a fourth event
  `source_type` — `bulk_database` — for the four ActiveRecord operations
  that bypass per-row callbacks: `delete_all`, `update_all`, `insert_all`,
  `upsert_all`. Implemented via a narrowly-filtered
  `ActiveSupport::Notifications.subscribe("sql.active_record")` subscription
  (`Capturers::BulkDatabaseCapturer`) — not a replacement for the existing
  callback-based DatabaseCapturer; the two run side by side under the
  same `capture_database` config flag.

  The new wire shape carries `model_class`, `operation`, `row_count`,
  `where_template` + sanitized `where_binds`, plus an operation-specific
  field (`set` for update_all, `columns` for insert_all/upsert_all).
  Insert/upsert ship column NAMES only — no values, per the product
  decision that bulk-row PII shouldn't ride the wire.

  Cascade case (`dependent: :delete_all` on a parent destroy) is
  captured automatically, since it produces the same SQL shape — the
  reader sees the parent destroy AND the cascade as sibling rows on the
  timeline.

  Resource attribution uses a `resource_id: "bulk:<row_count>"` sentinel,
  since individual row IDs are not knowable from the SQL without
  changing the customer's operation (which would violate the read-only
  principle).

### Changed
- `Sanitizer::SENSITIVE_PATTERNS` and the previous in-class
  `DatabaseCapturer::SENSITIVE_PATTERNS` (which had drifted) are now a
  single source of truth: `EzLogsAgent::SensitivePatterns::PATTERNS`.
  Both capturers + the new BulkDatabaseCapturer consult the same list.
  The merged list is the UNION of the previous two — no patterns
  removed; `passwd`, `pwd`, `cvv`, `cvc`, `pem`, `cipher`, `nonce`,
  `salt`, `digest`, `signature`, `hmac` all continue to be masked.
- `encrypts :foo` introspection (Rails 7+ `model.class.encrypted_attributes`)
  is now exposed as the standalone `EzLogsAgent::EncryptedAttributes`
  module, so both the per-row and bulk capturers consult it via the
  same path. Behavior unchanged for per-row.

### Limits (documented)
- Raw `connection.execute(sql)` calls are not captured (no
  notifications fire under `sql.active_record` with a recognizable
  shape). Use the typed bulk methods to get visibility.
- Specific row IDs affected by a bulk op are not captured — only the
  filter rule (WHERE columns + values) and row count. For per-row
  detail, use `find_each(&:destroy)` style which fires per-row
  callbacks.

## [0.1.10] — 2026-06-05

### Fixed
- `Sanitizer` no longer collapses ActiveJob keyword-argument hashes
  (those tagged with `_aj_ruby2_keywords`) to `"[Object]"` at the
  depth-3 cap. ActionMailer puts kwargs at two wrapper layers — an
  outer `{"args" => [kwargs_hash], "_aj_ruby2_keywords" => ["args"]}`
  payload and the kwargs hash itself, also marked. Each layer is
  framework noise; the depth budget now skips them so real kwargs
  survive the wire (e.g. `CompanyMailer.deleted(admin_email:, ...)`
  now ships `admin_email`/`company_name`/`deleted_at` instead of a
  single `"[Object]"`).

The carve-out is narrow: only hashes that actually carry the
`_aj_ruby2_keywords` marker are exempt. Customer-data hashes
without the marker still hit the depth cap unchanged, and
sensitive-key filtering (passwords, tokens, …) still runs on the
real kwargs entries — the wrapper is free to descend into, but
nothing inside it is exempt from masking. No wire-format change.

## [0.1.9] — 2026-06-05

### Fixed
- `Sanitizer` no longer collapses ActiveJob record references
  (`{"_aj_globalid" => "gid://app/Model/id"}`) to `"[Object]"` at the
  depth-3 cap. These one-key wrapper hashes pass through verbatim so
  the server can display *which* record a job ran on
  (e.g. ActionMailer's `Record 1` field now reads `User #42` instead
  of `[Object]`).

The carve-out is narrow: only the exact `{"_aj_globalid" => "gid://..."}`
shape is exempt. Multi-key hashes, non-GID values, and any other
nested structure still hit the existing graph-protection rules
(depth cap, array truncation, non-primitive collapse) unchanged. No
wire-format change.

## [0.1.8] — 2026-05-29

### Changed
- Install template (`rails generate ez_logs_agent:install`) now
  pre-fills `config.server_url` with the real SaaS endpoint
  (`https://app.ezlogs.io`) and `config.project_token` with
  `ENV["EZLOGS_API_KEY"]`, uncommented. Self-hosters override via
  `ENV["EZLOGS_SERVER_URL"]`. New customers only need to set one
  env var (the API key); they no longer have to know to uncomment
  the URL line or guess the right value.
- Documentation (`QUICKSTART.md`, `CONFIGURATION.md`, `FAQ.md`) uses
  the real product URLs (`app.ezlogs.io`, `ezlogs.io/pricing`)
  instead of `your-ezlogs-server.com` placeholders.

No wire-format or runtime-behavior changes. Existing customers'
already-generated initializer files are untouched — the generator
doesn't rewrite them. Only fresh installs see the new defaults.

## [0.1.7] — 2026-05-28

### Changed
- Gem `homepage` now points at the product site (`https://ezlogs.io/`)
  instead of the GitHub mirror, so the RubyGems "Homepage" link sends
  installers to the product. `source_code_uri` still points at the
  mirror. Metadata-only release; no code or wire change.

## [0.1.6] — 2026-05-24

### Added
- Optional `actor.principal` sub-field (`{ id:, label? }`) on the wire,
  carrying the human a `kind: "agent"` or `kind: "hybrid"` actor is
  acting on behalf of. Drops silently if malformed; existing callers
  unaffected. Lets the server narrate agent actions as
  "Claude updated employee, on behalf of Razvan" instead of
  attributing the change to either party alone.

### Internal
- Dropped a stray gemspec bump to `sidekiq ~> 8.1` that landed via an
  auto-merged dependabot PR without re-resolving `Gemfile.lock`. Dev
  deps are back in sync with the lockfile (`rails ~> 7.0`,
  `sqlite3 ~> 1.6`, `sidekiq ~> 7.0`); no runtime change for customers.

## [0.1.5] — 2026-05-17 — security release

### Security
- `DatabaseCapturer` no longer captures columns the host app declared
  `encrypts :foo` on. Rails 7+ decrypts attributes in memory before
  `saved_changes` fires, so without this guard the plaintext of every
  encrypted column was landing on the wire and in the EZLogs UI on
  every create / update. The new policy is declarative: at capture
  time we read `record.class.encrypted_attributes` (Rails 7+) and drop
  every name in that set, regardless of column name. If the host app
  encrypted it, we never capture it. Upgrade is strongly recommended
  for any deployment whose models use `encrypts`. Customers running
  0.1.4 or earlier should also scrub historical events for the
  affected column names — the data leaked in the past will stay in
  the event store until masked.
- `SENSITIVE_PATTERNS` (the secondary name-based denylist) now also
  matches `private_key`, `public_key`, `signing_key`, `pem`, `cipher`,
  `nonce`, `salt`, `digest`, `signature`, `hmac`. Belt-and-suspenders
  for columns that carry sensitive material but weren't declared
  `encrypts` (legacy code, manual hashing, externally-generated
  material).

## [0.1.4] — 2026-05-17

### Fixed
- `ActiveJobCapturer#sidekiq_adapter?` no longer triggers Rails to
  autoload `ActiveJob::QueueAdapters::SidekiqAdapter`. Rails registers
  that constant for lazy autoload even when sidekiq isn't in the host's
  bundle; the old `is_a?` check forced the adapter file to load, which
  `require`s sidekiq and raised `Gem::LoadError: sidekiq is not part of
  the bundle` on every job run for hosts using SolidQueue, GoodJob, or
  any other non-Sidekiq adapter. The check now compares the adapter
  class name string and never references the constant.

## [0.1.3] — 2026-05-17

### Fixed
- Include `lib/tasks/ez_logs_agent.rake` in the published gem. 0.1.2's
  gemspec used `lib/**/*.{rb,tt}` which didn't match `.rake` files; the
  railtie's `rake_tasks do; load 'tasks/...'; end` then raised
  `LoadError` on boot, breaking `assets:precompile` in any host app's
  Docker build. 0.1.2 yanked.

### Note
- 0.1.0, 0.1.1, 0.1.2 are all yanked. Use 0.1.3 or later.

## [0.1.2] — 2026-05-16

### Fixed
- Republish with correct file modes (0644) so the gem loads in
  privilege-dropping containers. 0.1.0 and 0.1.1 were built under a
  tight umask and shipped lib files at 0600, causing `LoadError` in
  any image that drops to a non-root user. Both prior versions yanked.

### Note
- 0.1.1 is yanked. Use 0.1.2 or later.

## [0.1.0] — 2025-12-18

Initial release.

### Added

**Event Capture:**
- HTTP request capture via Rack middleware
- GraphQL metadata enrichment (operation name, operation type)
- Sidekiq job capture via client and server middleware
- ActiveJob capture with Sidekiq adapter detection
- ActiveRecord lifecycle capture (create, update, destroy)

**Correlation:**
- Automatic correlation ID generation for HTTP requests
- Correlation propagation from HTTP to background jobs
- Correlation propagation from job to nested jobs
- Cross-technology correlation (Sidekiq ↔ ActiveJob)

**Transport:**
- Thread-safe in-memory buffer with overflow protection
- HTTP transport with configurable server URL
- Retry logic with exponential backoff
- Background flush scheduler (configurable interval)

**Rails Integration:**
- Zero-config setup via Railtie
- Auto-registration of HTTP middleware
- Auto-registration of Sidekiq middleware
- Auto-installation of ActiveJob hooks
- Auto-installation of database callbacks
- Graceful shutdown with final flush
- Rails generator for initializer (`rails generate ez_logs_agent:install`)

**Configuration:**
- `server_url` — EzLogs Server URL (required)
- `project_token` — Authentication token
- `capture_http` — Enable/disable HTTP capture
- `capture_jobs` — Enable/disable job capture
- `capture_database` — Enable/disable database capture
- `excluded_paths` — Paths to skip in HTTP capture
- `buffer_size` — Maximum events in memory
- `retry_attempts` — Retry count for failed sends
- `send_interval` — Seconds between flushes
- `log_level` — Logging verbosity

### Notes

- Best-effort delivery (events may be lost if server is unreachable)
- Correlation is best-effort (missing correlation IDs are acceptable)
- Not intended as an audit log (use PaperTrail or Audited for compliance)
- Agent never raises exceptions to host application
- Agent never blocks requests or job execution
