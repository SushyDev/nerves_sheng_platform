defmodule NervesSheng.ABUpdate.Confirmer do
  @moduledoc """
  Only started, by your own Application callback, when
  NervesSheng.Platform.boot!/0 has just returned :pending for the current
  boot (see the README for the wiring example). Auto-confirms
  after staying up for @confirm_after_ms, so a good update doesn't need a
  human to call NervesSheng.ABUpdate.confirm/0. If this process never gets
  to run - the app crash-loops before the timer fires - boot_check/0's
  attempt counter reverts the slot after enough boots instead.
  """
  use GenServer
  require Logger

  # Long enough for WiFi/SSH to come up so a bad update is still reachable
  # to investigate before it's "confirmed" - not a real health check.
  @confirm_after_ms 90_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl GenServer
  def init(_opts) do
    Process.send_after(self(), :confirm, @confirm_after_ms)
    {:ok, %{}}
  end

  @impl GenServer
  def handle_info(:confirm, state) do
    Logger.info("ABUpdate: slot stayed up #{@confirm_after_ms}ms - confirming")
    NervesSheng.ABUpdate.confirm()
    {:noreply, state}
  end
end
