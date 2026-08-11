defmodule NervesSheng.Hardware do
  @moduledoc "Hardware detection and device info for Nerves Sheng"

  def model_name do
    case File.read("/proc/device-tree/model") do
      {:ok, name} -> String.trim(name)
      :error -> "unknown"
    end
  end

  def board_id do
    case File.read("/proc/device-tree/qcom,board-id") do
      {:ok, data} ->
        data
        |> :binary.bin_to_list()
        |> Enum.take(4)
        |> Enum.map(&Integer.to_string(&1, 16))
        |> Enum.join("")
      :error -> nil
    end
  end

  def device_serial do
    case board_id() do
      nil -> "unconfigured"
      id -> "SHENG-#{String.upcase(id)}"
    end
  end

  def platform do
    model_name()
  end

  def mac_address(iface) when iface in [:wlan0, :eth0, :usb0] do
    case System.cmd("sh", ["-c", "ip link show #{iface} | grep ether | awk '{print $2}'"]) do
      {mac, 0} -> String.trim(mac)
      _ -> nil
    end
  rescue
    _ -> nil
  end
end
