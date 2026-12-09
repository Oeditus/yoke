defmodule Yoke.Cure.Checks.Finding do
  @moduledoc """
  Structured finding emitted by Cure bare-MetaAST static checks.
  """

  @enforce_keys [:rule, :category, :severity, :message]
  defstruct [
    :file,
    :line,
    :column,
    :rule,
    :category,
    :severity,
    :message,
    :suggestion
  ]

  @type severity :: :high | :medium | :low
  @type category :: :proof | :pipe | :tip | :style

  @type t :: %__MODULE__{
          file: String.t() | nil,
          line: pos_integer() | nil,
          column: pos_integer() | nil,
          rule: String.t(),
          category: category(),
          severity: severity(),
          message: String.t(),
          suggestion: String.t() | nil
        }

  @doc "Formats a finding as a concise single-line diagnostic `file:line: [rule] message`."
  @spec format_line(t()) :: String.t()
  def format_line(%__MODULE__{} = f) do
    file = f.file || "source.cure"
    line = f.line || 1
    col_part = if is_integer(f.column), do: ":#{f.column}", else: ""
    sev = f.severity |> Atom.to_string() |> String.upcase()
    "#{file}:#{line}#{col_part} [#{sev}] #{f.rule}: #{f.message}"
  end
end
