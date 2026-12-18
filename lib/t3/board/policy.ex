defmodule T3.Board.Policy do
  @moduledoc false

  defstruct [:roles, :latest, :completed, :turns, :snippet_length]

  def new(opts) do
    roles = Keyword.get(opts, :message_roles, :all)
    turns = Keyword.get(opts, :provider_turns, true)
    runs = Keyword.get(opts, :run_selection, :all)
    activity = Keyword.get(opts, :activity_timestamp, :latest)
    length = Keyword.get(opts, :snippet_length, 160)

    unless is_integer(length) and length >= 0,
      do: raise(ArgumentError, "expected :snippet_length to be a non-negative integer")

    unless roles == :all or (is_list(roles) and Enum.all?(roles, &is_binary/1)),
      do: raise(ArgumentError, "expected :message_roles to be :all or a list of role strings")

    unless is_boolean(turns) and runs in [:all, :latest] and
             activity in [:latest, :completed_or_requested],
           do: raise(ArgumentError, "invalid board activity policy")

    # Provider turns do not identify their owning run on the wire.
    %__MODULE__{
      roles: roles,
      latest: runs == :latest,
      turns: turns and runs == :all,
      completed: activity == :completed_or_requested,
      snippet_length: length
    }
  end

  def include_message?(%{roles: :all}, _), do: true
  def include_message?(%{roles: roles}, message), do: message["role"] in roles
end
