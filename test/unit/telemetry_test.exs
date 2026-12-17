defmodule AshClickhouse.TelemetryTest do
  @moduledoc "Unit tests for AshClickhouse.Telemetry span contract."
  use ExUnit.Case, async: true

  alias AshClickhouse.Telemetry

  @event [:ash_clickhouse, :query, :stop]
  @start_event [:ash_clickhouse, :query, :start]
  @exception_event [:ash_clickhouse, :query, :exception]

  # Named module handlers (rather than anonymous functions) so `:telemetry`
  # does not emit "local function handler" warnings.
  @doc false
  def handle_start(_event, _measurements, metadata, %{test_pid: pid}) do
    send(pid, {:start, metadata})
  end

  @doc false
  def handle_stop(_event, _measurements, metadata, %{test_pid: pid}) do
    send(pid, {:stop, metadata})
  end

  @doc false
  def handle_exception(_event, _measurements, metadata, %{test_pid: pid}) do
    send(pid, {:exception, metadata})
  end

  test "span returns the bare result of fun (contract-correct {result, %{}})" do
    result = Telemetry.span(MyResource, :read, "SELECT 1", fn -> 42 end)
    assert result == 42
  end

  test "span emits start and stop events with metadata" do
    test_pid = self()
    config = %{test_pid: test_pid}
    start_id = "telemetry-test-#{System.unique_integer([:positive])}"
    stop_id = "telemetry-stop-#{System.unique_integer([:positive])}"

    :telemetry.attach(start_id, @start_event, &__MODULE__.handle_start/4, config)
    :telemetry.attach(stop_id, @event, &__MODULE__.handle_stop/4, config)

    on_exit(fn ->
      :telemetry.detach(start_id)
      :telemetry.detach(stop_id)
    end)

    Telemetry.span(MyResource, :read, "SELECT 1", fn -> :ok end)

    assert_received {:start, start_meta}
    assert start_meta.resource == MyResource
    assert start_meta.query == "SELECT 1"
    assert_received {:stop, stop_meta}
    assert stop_meta.resource == MyResource
  end

  test "span lets exceptions propagate so the :exception event fires" do
    test_pid = self()
    ref = "telemetry-exc-#{System.unique_integer([:positive])}"

    :telemetry.attach(ref, @exception_event, &__MODULE__.handle_exception/4, %{test_pid: test_pid})

    on_exit(fn -> :telemetry.detach(ref) end)

    assert_raise RuntimeError, "boom", fn ->
      Telemetry.span(MyResource, :read, "SELECT 1", fn -> raise "boom" end)
    end

    assert_received {:exception, _meta}
  end

  # ==========================================================================
  # 13. Telemetry :stop distinguishes success from failure
  # ==========================================================================

  # Named module handler (rather than an anonymous function) so `:telemetry`
  # does not emit "local function handler" warnings.
  @doc false
  def handle_telemetry_stop(_event, _measurements, metadata, %{test_pid: pid}) do
    send(pid, {:stop, metadata})
  end

  describe "Telemetry.span/4 status metadata" do
    test ":stop metadata carries status: :ok on success" do
      test_pid = self()
      ref = "telemetry-status-ok-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        ref,
        [:ash_clickhouse, :query, :stop],
        &__MODULE__.handle_telemetry_stop/4,
        %{test_pid: test_pid}
      )

      on_exit(fn -> :telemetry.detach(ref) end)

      Telemetry.span(MyResource, :read, "SELECT 1", fn -> {:ok, []} end)

      assert_received {:stop, meta}
      assert meta.status == :ok
    end

    test ":stop metadata carries status: :error on returned error" do
      test_pid = self()
      ref = "telemetry-status-err-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        ref,
        [:ash_clickhouse, :query, :stop],
        &__MODULE__.handle_telemetry_stop/4,
        %{test_pid: test_pid}
      )

      on_exit(fn -> :telemetry.detach(ref) end)

      Telemetry.span(MyResource, :read, "SELECT 1", fn -> {:error, :boom} end)

      assert_received {:stop, meta}
      assert meta.status == :error
    end
  end
end
