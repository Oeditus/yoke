defmodule Yoke.Cure.Config do
  @moduledoc """
  Resolves Cure-specific configuration from `.yoke/config.json` (under the
  `"cure"` key) merged with explicit option overrides.

  ## Default configuration

      %{
        enforce_pipes: true,
        pipe_min_depth: 2,
        enforce_proofs: :warn,
        forbid_assumptions: true,
        enable_tips: true,
        auto_check_on_write: false,
        auto_explain_errors: true,
        auto_mcp: true
      }
  """

  @defaults %{
    enforce_pipes: true,
    pipe_min_depth: 2,
    enforce_proofs: :warn,
    forbid_assumptions: true,
    enable_tips: true,
    auto_check_on_write: false,
    auto_explain_errors: true,
    auto_mcp: true
  }

  @type t :: %{
          enforce_pipes: boolean(),
          pipe_min_depth: pos_integer(),
          enforce_proofs: :strict | :warn | :off,
          forbid_assumptions: boolean(),
          enable_tips: boolean(),
          auto_check_on_write: boolean(),
          auto_explain_errors: boolean(),
          auto_mcp: boolean()
        }

  @doc "Returns the default Cure configuration map."
  @spec defaults() :: t()
  def defaults, do: @defaults

  @doc """
  Loads the effective Cure configuration for `cwd`, merging defaults,
  `.yoke/config.json` `"cure"` settings, and explicit `opts`.
  """
  @spec resolve(String.t(), keyword()) :: t()
  def resolve(cwd \\ ".", opts \\ []) do
    file_cfg = load_file_config(cwd)

    @defaults
    |> merge_file_config(file_cfg)
    |> merge_opts(opts)
  end

  defp load_file_config(cwd) do
    case Yoke.Config.load_config(cwd) do
      %{"cure" => map} when is_map(map) -> map
      _ -> %{}
    end
  rescue
    _ -> %{}
  end

  defp merge_file_config(cfg, map) when map_size(map) == 0, do: cfg

  defp merge_file_config(cfg, map) do
    cfg
    |> maybe_put_bool(:enforce_pipes, Map.get(map, "enforce_pipes"))
    |> maybe_put_pos_int(:pipe_min_depth, Map.get(map, "pipe_min_depth"))
    |> maybe_put_proof_mode(:enforce_proofs, Map.get(map, "enforce_proofs"))
    |> maybe_put_bool(:forbid_assumptions, Map.get(map, "forbid_assumptions"))
    |> maybe_put_bool(:enable_tips, Map.get(map, "enable_tips"))
    |> maybe_put_bool(:auto_check_on_write, Map.get(map, "auto_check_on_write"))
    |> maybe_put_bool(:auto_explain_errors, Map.get(map, "auto_explain_errors"))
    |> maybe_put_bool(:auto_mcp, Map.get(map, "auto_mcp"))
  end

  defp merge_opts(cfg, opts) when is_list(opts) do
    cfg
    |> maybe_put_bool(:enforce_pipes, Keyword.get(opts, :enforce_pipes))
    |> maybe_put_pos_int(:pipe_min_depth, Keyword.get(opts, :pipe_min_depth))
    |> maybe_put_proof_mode(:enforce_proofs, Keyword.get(opts, :enforce_proofs))
    |> maybe_put_bool(:forbid_assumptions, Keyword.get(opts, :forbid_assumptions))
    |> maybe_put_bool(:enable_tips, Keyword.get(opts, :enable_tips))
    |> maybe_put_bool(:auto_check_on_write, Keyword.get(opts, :auto_check_on_write))
    |> maybe_put_bool(:auto_explain_errors, Keyword.get(opts, :auto_explain_errors))
    |> maybe_put_bool(:auto_mcp, Keyword.get(opts, :auto_mcp))
  end

  defp maybe_put_bool(cfg, key, val) when is_boolean(val), do: Map.put(cfg, key, val)
  defp maybe_put_bool(cfg, _key, _val), do: cfg

  defp maybe_put_pos_int(cfg, key, val) when is_integer(val) and val >= 2,
    do: Map.put(cfg, key, val)

  defp maybe_put_pos_int(cfg, _key, _val), do: cfg

  defp maybe_put_proof_mode(cfg, key, val) when val in [:strict, :warn, :off],
    do: Map.put(cfg, key, val)

  defp maybe_put_proof_mode(cfg, key, "strict"), do: Map.put(cfg, key, :strict)
  defp maybe_put_proof_mode(cfg, key, "warn"), do: Map.put(cfg, key, :warn)
  defp maybe_put_proof_mode(cfg, key, "off"), do: Map.put(cfg, key, :off)
  defp maybe_put_proof_mode(cfg, _key, _val), do: cfg
end
