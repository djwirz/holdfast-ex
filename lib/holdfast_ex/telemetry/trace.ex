defmodule HoldfastEx.Trace do
  @moduledoc """
  One bid's trace (spec §8), over the OpenTelemetry API.

  Only a bid request starts a trace (`root/3`). Every other span is a `child/3`:
  it is made only inside a trace, so sweeps and HoldKeeper passes don't each start
  one of their own.

  A trace's context lives in the process dictionary, so it doesn't follow a
  message. Whoever sends one takes `context/0` along, and the receiver runs under
  it with `with_context/2`. Attributes are ids only: never a user, a login, a key
  or a secret.
  """

  require OpenTelemetry.Tracer, as: Tracer

  alias OpenTelemetry.Ctx

  @doc "Starts a trace around `fun`, as the server side of a request."
  def root(name, attributes, fun) do
    Tracer.with_span name, %{kind: :server, attributes: attributes} do
      fun.()
    end
  end

  @doc "A span around `fun`, if this process is in a trace. Otherwise just `fun`."
  def child(name, attributes \\ %{}, fun) do
    if tracing?() do
      Tracer.with_span name, %{attributes: attributes} do
        fun.()
      end
    else
      fun.()
    end
  end

  @doc "Adds attributes to the current span, if there is one."
  def set(attributes) do
    Tracer.set_attributes(attributes)
    :ok
  end

  def tracing?, do: Tracer.current_span_ctx() != :undefined

  @doc "This process's context, to send along with a message."
  def context, do: Ctx.get_current()

  @doc "Runs `fun` under another process's context, then puts ours back."
  def with_context(context, fun) do
    token = Ctx.attach(context)

    try do
      fun.()
    after
      Ctx.detach(token)
    end
  end
end
