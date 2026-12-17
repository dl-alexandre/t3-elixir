defmodule T3.Project do
  @moduledoc """
  A project ID bound to an MCP client and optional live event callbacks.

  Create with `T3.project/3`. This is a value. The caller owns the MCP
  connection and any credentials used by the RPC connection provider.
  """

  @derive {Inspect, only: [:id]}
  @enforce_keys [:id, :client]
  defstruct [:id, :client, :connect, :on_event]

  @type t :: %__MODULE__{
          id: String.t(),
          client: T3.Client.t(),
          connect: (-> {:ok, keyword()} | {:error, term()}) | nil,
          on_event: (term() -> :ok | {:error, :busy}) | nil
        }

  @doc false
  @spec new(T3.Client.t(), String.t(), keyword()) :: t()
  def new(%T3.Client{} = client, id, opts) do
    opts = Keyword.validate!(opts, [:connect, :on_event])

    unless is_binary(id) and String.trim(id) != "" do
      raise ArgumentError, "expected a nonempty project ID"
    end

    unless (is_nil(opts[:connect]) or is_function(opts[:connect], 0)) and
             (is_nil(opts[:on_event]) or is_function(opts[:on_event], 1)) do
      raise ArgumentError, "expected a zero-arity :connect and a one-arity :on_event callback"
    end

    %__MODULE__{client: client, id: id, connect: opts[:connect], on_event: opts[:on_event]}
  end
end
