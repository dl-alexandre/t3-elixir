defmodule T3.HTTP.Metadata do
  @moduledoc "Read a T3 server's public environment descriptor or just its ID."

  alias T3.{Error, HTTP}

  @doc "GET `/.well-known/t3/environment`. Body encoding: none."
  @spec descriptor(HTTP.t(), keyword()) :: {:ok, HTTP.Response.t()} | {:error, Error.t()}
  def descriptor(client, opts \\ []), do: HTTP.call(client, :metadata_descriptor, opts)

  @doc """
  Read the environment ID from the public descriptor. No token is required.

  Returns a protocol error for a successful response without a valid ID.
  HTTP and transport errors pass through unchanged.
  """
  @spec environment_id(HTTP.t()) :: {:ok, String.t()} | {:error, Error.t()}
  def environment_id(client) do
    with {:ok, response} <- descriptor(client) do
      case response.body do
        %{"environmentId" => id} when is_binary(id) ->
          if id != "" and String.trim(id) == id, do: {:ok, id}, else: invalid_descriptor(response)

        _ ->
          invalid_descriptor(response)
      end
    end
  end

  defp invalid_descriptor(response) do
    {:error,
     %Error{kind: :protocol, message: "invalid T3 environment descriptor", details: response}}
  end
end
