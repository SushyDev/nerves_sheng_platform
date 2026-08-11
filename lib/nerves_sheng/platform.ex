defmodule NervesSheng.Platform do
  @moduledoc """
  Single entry point for everything this package does at boot. Call
  `boot!/0` once, early, from your own `Application.start/2` (before the
  rest of your supervision tree starts) - see the README for the full
  wiring example.

  Runs, in order:

    1. `NervesSheng.RuntimeOverrides.install/0` - sets the KV `serial_number`
       from the real device board-id.
    2. `NervesSheng.HardwareModules.load!/0` - loads WiFi/audio kernel
       modules (timeout-guarded - see its moduledoc for why this runs here
       and not synchronously in erlinit).
    3. `NervesSheng.DataMount.mount/0` - mounts (and self-heals: grows +
       adds back the ext4 journal on) the `data` partition at `/data`.
    4. `NervesSheng.ABUpdate.ensure_active_metadata!/0` - seeds nerves_fw_*
       KV metadata for the active slot if it's still missing (genesis
       fastboot flash never ran fwup, so never wrote it).
    5. `NervesSheng.ABUpdate.boot_check/0` - confirm/revert bookkeeping for
       a pending A/B slot switch.

  Returns `boot_check/0`'s result (`:confirmed`, `:pending`, or `:reverted`)
  so your Application callback can decide whether to start
  `NervesSheng.ABUpdate.Confirmer`.
  """

  @doc "Runs the full boot sequence. See moduledoc."
  def boot! do
    NervesSheng.RuntimeOverrides.install()
    NervesSheng.HardwareModules.load!()
    NervesSheng.DataMount.mount()
    NervesSheng.ABUpdate.ensure_active_metadata!()
    boot_status = NervesSheng.ABUpdate.boot_check()

    if boot_status == :confirmed do
      NervesSheng.ABUpdate.mark_boot_successful()
    end

    boot_status
  end
end
