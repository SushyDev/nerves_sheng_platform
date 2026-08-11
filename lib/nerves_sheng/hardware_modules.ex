defmodule NervesSheng.HardwareModules do
  @moduledoc """
  Loads WiFi/audio kernel modules (see
  board/xiaomi_sheng/rootfs_overlay/usr/bin/load-hw-modules.sh in
  nerves_system_sheng) - no udev/mdev hotplug auto-loading on this system,
  so this has to happen explicitly.

  Deliberately NOT run via erlinit's `--pre-run-exec`: that runs
  synchronously, before Erlang starts at all, and the WCN7850 WiFi chip's
  power-on sequence has a still-unresolved hang (MHI stuck at "Wait for
  device to enter SBL or Mission mode", confirmed on hardware to never time
  out on its own). Running it here instead, after Erlang/the console are
  already up, means a hardware-side hang doesn't prevent reaching a working,
  reachable device - wrapped in a timeout so the caller doesn't block
  forever either.
  """

  require Logger

  @script "/usr/bin/load-hw-modules.sh"
  @timeout_ms 10_000

  @doc "Loads hardware modules. Never raises or blocks the caller past the timeout."
  def load! do
    task = Task.async(fn -> System.cmd("sh", [@script], stderr_to_stdout: true) end)

    case Task.yield(task, @timeout_ms) do
      {:ok, {_output, 0}} ->
        Logger.info("HardwareModules: loaded (#{@script})")
        :ok

      {:ok, {output, code}} ->
        Logger.warning("HardwareModules: #{@script} exited #{code}: #{output}")
        {:error, :exit_code}

      nil ->
        Logger.warning(
          "HardwareModules: #{@script} didn't finish within #{@timeout_ms}ms - " <>
            "abandoning it (whatever it started keeps running in the background)"
        )

        {:error, :timeout}
    end
  end
end
