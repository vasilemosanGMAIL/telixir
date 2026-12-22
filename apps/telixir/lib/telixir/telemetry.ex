defmodule Telixir.Telemetry do
  @moduledoc """
  The `:telemetry` events the client emits, for metrics, tracing and alerts.

  Attach with `:telemetry.attach_many/4`, or give `events/0` to a reporter such as
  `Telemetry.Metrics`:

      :telemetry.attach_many("my-app-telegram", Telixir.Telemetry.events(), &MyApp.Telegram.handle_event/4, nil)

      # Telemetry.Metrics, in your telemetry supervisor:
      [
        summary("telixir.request.stop.duration", unit: {:native, :millisecond}, tags: [:method]),
        counter("telixir.request.retry.wait", tags: [:reason]),
        counter("telixir.connection.down.system_time", tags: [:client, :reason]),
        counter("telixir.updates.gap.count", tags: [:client]),
        counter("telixir.handler.exception.system_time", tags: [:handler, :error])
      ]

  Handlers run in the process that emits the event (often a caller's, sometimes the
  client's), so keep them quick: a slow handler slows the client.

  Every event's metadata has `:client`, the client's `:name`. No event carries a message's
  content, a phone number, a key or the arguments of a request. One carries a person's id: the
  `:chat` of `[:telixir, :handler, :exception]` (see there).

  ## Requests

  `[:telixir, :request, :start | :stop | :exception]`: a `:telemetry.span/3` around each call to
  Telegram, from `Telixir.invoke/3` and from every function built on it (sending, history,
  downloads and so on). It starts once the account's connection is ready, and it includes the
  retries and the waits between them. A download's parts from a file DC are spans too, and
  importing the login there is part of the first one.

    * Measurements: `:system_time` and `:monotonic_time` on `:start`; `:duration` (native
      units) and `:monotonic_time` on `:stop` and `:exception`.
    * Metadata: `:client`; `:dc`, the DC it went to (the account's home DC, or a file DC);
      `:method`, the TL name of the request (`:"messages.sendMessage"`).
      `:stop` adds `:result` (`:ok` or `:error`) and `:error`, the `Telixir.Error` type or `nil`;
      `:exception` adds `:kind`, `:reason` and `:stacktrace` as `:telemetry.span/3` does.

  `[:telixir, :request, :retry]`: a call is sent again.

    * Measurements: `:wait`, the ms slept first (0 when it isn't).
    * Metadata: `:client`, `:dc`, `:method`; `:reason`, which is `:flood_wait` (a
      `FLOOD_WAIT` at or below `:flood_sleep_threshold`), `:server_error` (Telegram's 500s),
      `:migrate` (the account moves to another DC), `:reinit` (the connection is set up
      again), `:reimport` (the login is imported on a file DC again) or `:cdn_fallback` (a
      download part the CDN DC couldn't give, or that failed its hash check, is fetched from
      the file's own DC; `:dc` is the CDN DC); `:error`, the `Telixir.Error` type that caused
      it.

  A `FLOOD_WAIT` too long to sleep through isn't retried: it's a `:stop` with
  `error: :flood_wait`.

  ## Connections

  `[:telixir, :connection, :down]`: a connection to a DC dropped. The client reconnects by itself,
  with a backoff that grows to 30 s; requests wait for it, within their `:timeout`.

    * Measurements: `:system_time`.
    * Metadata: `:client`; `:dc`, the DC id; `:reason`, such as `{:socket, :closed}`,
      `:handshake_timeout` or `{:transport, -404}` (atoms and codes only).

  ## Updates

  `[:telixir, :updates, :gap]`: updates were missing for 500 ms, so the client asks Telegram for
  them.

    * Measurements: `:count`, the number of sequences with a gap.
    * Metadata: `:client`; `:scopes`, a list of `:common` (private chats and small groups) and
      `{:channel, id}`.

  `[:telixir, :updates, :difference]`: the client asks Telegram for what it missed, after a gap,
  at start, after 15 minutes without updates, or when Telegram says there's too much. Retries
  of a failed request count again.

    * Measurements: `:system_time`.
    * Metadata: `:client`; `:scope`, which is `:state` (the first start), `:common` or
      `{:channel, id}`.

  ## Handlers

  `[:telixir, :handler, :exception]`: a `Telixir.Handler` callback raised, threw or exited. The update is
  skipped and the chat's state starts again from `init_chat/2` (when `init_chat/2` itself
  fails, the update is skipped and the chat's worker stops).

    * Measurements: `:system_time`.
    * Metadata: `:client`; `:handler`, the module; `:chat`, the chat id (or `:global`).
      In a private chat that's the other person's Telegram id, personal data under the GDPR:
      a handler that logs or stores it needs a reason to;
      `:callback`, such as `:handle_message` or `:init_chat`; `:update`, the update's TL name
      (`nil` for `:init_chat`); `:kind` (`:error`, `:throw` or `:exit`); `:error`, the
      exception's module (or `:throw` / `:exit`); `:stacktrace`, with arities instead of
      arguments, since the arguments hold messages and state. With the handler's
      `crash_details: true` (tests and development only), `:message` too: the exception's
      message, which can quote what the update held.
  """

  @typedoc "An event name: `[:telixir, area, event]`, such as `[:telixir, :request, :stop]`."
  @type event :: [
          :telixir
          | :request
          | :connection
          | :updates
          | :handler
          | :start
          | :stop
          | :exception
          | :retry
          | :down
          | :gap
          | :difference,
          ...
        ]

  @events [
    [:telixir, :request, :start],
    [:telixir, :request, :stop],
    [:telixir, :request, :exception],
    [:telixir, :request, :retry],
    [:telixir, :connection, :down],
    [:telixir, :updates, :gap],
    [:telixir, :updates, :difference],
    [:telixir, :handler, :exception]
  ]

  @doc """
  Every event the client emits.

      iex> [:telixir, :connection, :down] in Telixir.Telemetry.events()
      true
  """
  @spec events() :: [event(), ...]
  def events, do: @events
end
