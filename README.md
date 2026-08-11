# NervesShengPlatform

Real GPT/UFS-LUN A/B updates, self-healing `data`-partition provisioning, and
hardware identification for [`nerves_system_sheng`](https://github.com/SushyDev/nerves_system_sheng)
(Xiaomi Pad 6S Pro / "sheng"). If you're building a Nerves app on top of that
system, you need this - it's not optional glue, it's how the A/B safety net
and the writable `data` partition actually work on this hardware.

## Why this is a separate package

`nerves_system_sheng` is a Buildroot system definition - it produces a
kernel and rootfs, but Nerves systems can't inject application-level Elixir
code (GenServers, `Application` callbacks) into whatever app you build on
top of them. That has to be a real dependency that you wire into your own
supervision tree. This package is that dependency.

## What it does

- **Kernel A/B** (`NervesSheng.ABUpdate`): flips the real GPT partition-attribute
  bits + UFS boot-LUN selector between `boot_a`/`boot_b`, with a
  confirm/revert safety net (auto-reverts if the new slot crash-loops).
- **Data partition self-healing** (`NervesSheng.DataMount`): mounts the
  `data` partition at `/data`, growing it to the partition's real size and
  restoring its ext4 journal via on-device `resize2fs`/`tune2fs`/`e2fsck` -
  needed because this device's fastboot/ABL corrupts a journal if one is
  present in a *transferred* image (see moduledoc for the full story). All
  three commands are idempotent, so this is safe to run unconditionally on
  every boot.
- **Persistent KV backend** (`NervesSheng.KVBackend.File`): this device has
  no U-Boot environment block, so `Nerves.Runtime.KV` needs a different
  persistent backend - a plain key=value file on `/data` that survives a
  reboot.
- **Hardware identification** (`NervesSheng.Hardware`,
  `NervesSheng.RuntimeOverrides`): reads the real board-id out of the device
  tree and sets it as `Nerves.Runtime.KV`'s `serial_number`.

## Installation

```elixir
def deps do
  [
    {:nerves_sheng_platform, "~> 0.1"},
    # or, while developing against a local checkout:
    # {:nerves_sheng_platform, path: "../nerves_sheng_platform"}
  ]
end
```

## Wiring it in

Call `NervesSheng.Platform.boot!/0` once, early, from your own
`Application.start/2` - before the rest of your supervision tree starts.
It returns the A/B status (`:confirmed`, `:pending`, or `:reverted`), which
you use to decide whether to start `NervesSheng.ABUpdate.Confirmer`:

```elixir
defmodule MyApp.Application do
  use Application

  def start(_type, _args) do
    ab_status = NervesSheng.Platform.boot!()

    children =
      case ab_status do
        :pending -> [NervesSheng.ABUpdate.Confirmer]
        _ -> []
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: MyApp.Supervisor)
  end
end
```

You also need to point `Nerves.Runtime`'s KV backend at the file-backed one,
in `config/target.exs`:

```elixir
config :nerves_runtime,
  kv_backend: {NervesSheng.KVBackend.File, path: "/data/nerves_sheng/kv.env"}
```

## One-time device bootstrap

A fresh device doesn't have the `rootfs_a`/`rootfs_b`/`data` partition split
yet - it needs a one-time GPT migration and fastboot provisioning pass
before any of the above does anything useful. See `nerves_system_sheng`'s
own OTA/flashing docs for the full three-phase bootstrap procedure
(single-partition install → `NervesSheng.ABUpdate.PartitionMigration.run/0`
→ per-slot reflash).

## License

Apache-2.0, see [LICENSE](LICENSE).
