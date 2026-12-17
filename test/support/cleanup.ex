defmodule AshClickhouse.TestSupport.Cleanup do
  @moduledoc false
  # Test-only cleanup helpers for global state that outlives a test process.

  alias AshClickhouse.Connection

  @doc """
  Removes any cached connection struct for `name` and kills its client process
  if it is still alive.

  Safe to call from `on_exit/1` (where the test process has already exited, so
  a connection started with `Connection.start_link/1` may already be dead).
  """
  @spec connection(atom()) :: :ok
  def connection(name) do
    case :persistent_term.get({Connection, name}, nil) do
      %Connection{pid: pid} ->
        :persistent_term.erase({Connection, name})
        :persistent_term.erase({Connection, name, :monitor_ref})

        if is_pid(pid) and Process.alive?(pid) do
          Process.exit(pid, :kill)
        end

        :ok

      _ ->
        :ok
    end
  end
end
