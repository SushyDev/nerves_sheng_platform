# Changelog

## v0.1.0

Initial release, extracted from the `nerves_sheng_app` application code so
other apps building on `nerves_system_sheng` can use it too.

- Real GPT/UFS-LUN kernel A/B (`NervesSheng.ABUpdate`) with confirm/revert
  safety net (`NervesSheng.ABUpdate.Confirmer`).
- One-time `userdata` → `rootfs_a`/`rootfs_b`/`data` GPT migration
  (`NervesSheng.ABUpdate.PartitionMigration`).
- Self-healing `data` partition mount/grow/journal
  (`NervesSheng.DataMount`).
- File-backed persistent KV store (`NervesSheng.KVBackend.File`).
- Hardware identification (`NervesSheng.Hardware`,
  `NervesSheng.RuntimeOverrides`).
- `NervesSheng.Platform.boot!/0` single entry point tying the above
  together for a consuming app's `Application.start/2`.
