defmodule T3.TelemetryTestHandler do
  @moduledoc false

  def handle(event, measurements, metadata, owner) do
    send(owner, {:telemetry_event, event, measurements, metadata})
  end

  def timing(_, measurements, metadata, owner) do
    send(owner, {:timing, self(), measurements, metadata})
  end
end
