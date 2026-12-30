defmodule Yoke.Validation.JSONTest do
  use ExUnit.Case, async: true

  alias Yoke.Validation.JSON

  test "validate_arguments/2 verifies required fields and property types" do
    schema = %{
      "type" => "object",
      "properties" => %{
        "path" => %{"type" => "string"},
        "count" => %{"type" => "integer"}
      },
      "required" => ["path"]
    }

    assert :ok = JSON.validate_arguments(schema, %{"path" => "lib/app.ex", "count" => 5})

    assert {:error, "Missing required argument(s): path"} =
             JSON.validate_arguments(schema, %{"count" => 5})

    assert {:error, _} = JSON.validate_arguments(schema, %{"path" => 123})
  end

  test "validate_arguments/2 tolerates unknown extra keys without crashing or creating atoms" do
    schema = %{
      "type" => "object",
      "properties" => %{"path" => %{"type" => "string"}},
      "required" => ["path"]
    }

    novel_key = "never_seen_extra_key_#{System.unique_integer([:positive])}"

    assert :ok =
             JSON.validate_arguments(schema, %{
               "path" => "lib/app.ex",
               novel_key => "extra_value"
             })

    assert_raise ArgumentError, fn -> String.to_existing_atom(novel_key) end
  end
end
