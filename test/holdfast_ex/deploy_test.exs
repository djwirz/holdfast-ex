defmodule HoldfastEx.DeployTest do
  @moduledoc """
  What the deploy leans on: production's refusals (spec §9), the health check, and
  a demo auction that is always there.
  """

  use HoldfastEx.Test.DBCase, async: false

  import HoldfastEx.Test.HTTP

  alias HoldfastEx.DemoKeeper
  alias HoldfastEx.Production

  @moduletag capture_log: true

  @good [
    production: true,
    app_origin: "https://demo.example",
    dev_sign_in: false,
    secure_cookies: true,
    payments: HoldfastEx.Payments.Stripe,
    github_client_id: "id",
    github_client_secret: "secret",
    alias_key: String.duplicate("k", 32)
  ]

  test "good settings start" do
    assert Production.check_config!(@good) == :ok
  end

  test "each unsafe setting is refused, without echoing it" do
    for {key, value, names} <- [
          {:app_origin, "http://demo.example", "APP_ORIGIN"},
          {:app_origin, "https://demo.example/", "APP_ORIGIN"},
          {:app_origin, nil, "APP_ORIGIN"},
          {:dev_sign_in, true, "dev sign-in"},
          {:secure_cookies, false, "Secure"},
          {:payments, HoldfastEx.Payments.Memory, "STRIPE_SECRET_KEY"},
          {:payments, HoldfastEx.Payments.HttpFake, "STRIPE_SECRET_KEY"},
          {:github_client_secret, nil, "GITHUB_CLIENT_SECRET"},
          {:alias_key, "short-and-secret", "ALIAS_KEY"}
        ] do
      env = Keyword.put(@good, key, value)
      error = assert_raise ArgumentError, fn -> Production.check_config!(env) end
      assert error.message =~ names
      if key == :alias_key, do: refute(error.message =~ value)
    end
  end

  test "outside production nothing is checked" do
    assert Production.check_config!(production: false) == :ok
  end

  test "the health check answers" do
    base = start_server()
    assert %{status: 200, body: "ok"} = request(base, :get, "/healthz")
  end

  describe "the demo keeper" do
    @opts [seconds: 3_600, spare_seconds: 600]

    defp demos do
      for %{title: title} = auction <- EventStore.list_auctions(),
          title == DemoKeeper.title(),
          do: auction
    end

    test "opens one when there is none, and no second while it lasts" do
      assert DemoKeeper.run(@opts) == :ok
      assert [%{status: "open", id: id}] = demos()
      assert is_pid(server(id))

      DemoKeeper.run(@opts)
      assert [_one] = demos()
    end

    test "opens the next while the last still has a little left" do
      DemoKeeper.run(seconds: 300, spare_seconds: 600)
      DemoKeeper.run(@opts)
      assert [_, _] = demos()
    end

    test "someone else's auction doesn't count" do
      open_auction()
      DemoKeeper.run(@opts)
      assert [_demo] = demos()
    end
  end
end
