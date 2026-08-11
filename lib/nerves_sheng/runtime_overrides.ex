defmodule NervesSheng.RuntimeOverrides do
  @moduledoc "Override Nerves.Runtime functions with hardware-specific info"

  def install do
    override_kv_store()
  end

  defp override_kv_store do
    serial = NervesSheng.Hardware.device_serial()

    try do
      Nerves.Runtime.KV.put("serial_number", serial)
    rescue
      _ -> :ok
    end
  end
end
