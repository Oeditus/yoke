defmodule Yoke.PRReview.AIDescriptionTest do
  use ExUnit.Case, async: false

  alias Yoke.Interaction
  alias Yoke.Interaction.Policy
  alias Yoke.Interaction.TTY
  alias Yoke.PRReview.AIDescription

  defmodule TestInteraction do
    @behaviour Yoke.Interaction

    @impl true
    def ask(kind, context) do
      if pid = Process.get(:pr_ai_test_pid) do
        send(pid, {:interaction_ask, kind, context})
      end

      Process.get(:pr_ai_test_answer, :deny)
    end
  end

  setup do
    prior = Application.get_env(:yoke, :interaction)
    Application.put_env(:yoke, :interaction, TestInteraction)
    Process.put(:pr_ai_test_pid, self())
    Process.put(:pr_ai_test_answer, :approve)

    on_exit(fn ->
      if prior == nil,
        do: Application.delete_env(:yoke, :interaction),
        else: Application.put_env(:yoke, :interaction, prior)
    end)

    :ok
  end

  describe "analyze/3" do
    test "returns full_ai: false for empty descriptions without calling LLM" do
      ctx = sample_ctx(pr_body: "   ")

      verdict =
        AIDescription.analyze(ctx, [],
          chat_fn: fn _, _, _ -> flunk("empty body should not call LLM") end
        )

      assert verdict.full_ai == false
    end

    test "flags known AI bot authors and explicit AI attributions heuristically" do
      bot_ctx = sample_ctx(pr_author: "copilot[bot]", pr_author_is_bot: true)

      verdict =
        AIDescription.analyze(bot_ctx, [],
          chat_fn: fn _, _, _ -> flunk("heuristic should not call LLM") end
        )

      assert verdict.full_ai == true
      assert verdict.confidence == "high"

      attr_ctx =
        sample_ctx(pr_body: "## Summary\nRefactored parser.\n\nGenerated with Claude Code")

      verdict2 =
        AIDescription.analyze(attr_ctx, [],
          chat_fn: fn _, _, _ -> flunk("heuristic should not call LLM") end
        )

      assert verdict2.full_ai == true
    end

    test "consults LLM classifier and requires medium or high confidence for full_ai" do
      ctx = sample_ctx(pr_body: "This PR seamlessly elevates the robustness of the module.")

      verdict =
        AIDescription.analyze(ctx, [],
          chat_fn: fn _msgs, _tools, _opts ->
            {:ok,
             %{
               content:
                 ~s({"full_ai": true, "confidence": "high", "reason": "unedited LLM summary prose"})
             }}
          end
        )

      assert verdict.full_ai == true
      assert verdict.reason == "unedited LLM summary prose"

      low_conf =
        AIDescription.analyze(ctx, [],
          chat_fn: fn _msgs, _tools, _opts ->
            {:ok,
             %{content: ~s({"full_ai": true, "confidence": "low", "reason": "might be template"})}}
          end
        )

      assert low_conf.full_ai == false

      human =
        AIDescription.analyze(ctx, [],
          chat_fn: fn _msgs, _tools, _opts ->
            {:ok,
             %{
               content:
                 ~s({"full_ai": false, "confidence": "high", "reason": "concise human explanation"})
             }}
          end
        )

      assert human.full_ai == false
    end
  end

  describe "check_before_review/3" do
    test "skips check for non-PR branch reviews and empty PR descriptions" do
      branch_ctx = sample_ctx(pr_number: nil)

      assert :continue ==
               AIDescription.check_before_review(branch_ctx, nil,
                 chat_fn: fn _, _, _ -> flunk("should not run for branch reviews") end
               )

      empty_pr_ctx = sample_ctx(pr_body: "")

      assert :continue ==
               AIDescription.check_before_review(empty_pr_ctx, nil,
                 chat_fn: fn _, _, _ -> flunk("should not run for empty PR body") end
               )
    end

    test "continues immediately when description is human-written" do
      ctx = sample_ctx(pr_body: "Fixes crash when config file is missing.")

      chat_fn = fn _, _, _ ->
        {:ok, %{content: ~s({"full_ai": false, "confidence": "high", "reason": "human"})}}
      end

      assert :continue ==
               AIDescription.check_before_review(ctx, nil,
                 chat_fn: chat_fn,
                 io_puts: fn _ -> :ok end
               )

      refute_received {:interaction_ask, _, _}
    end

    test "prompts user when full-AI is suspected and continues when approved" do
      ctx = sample_ctx(pr_body: "Generated with Claude Code\nComprehensive refactoring.")
      Process.put(:pr_ai_test_answer, :approve)

      assert :continue ==
               AIDescription.check_before_review(ctx, nil,
                 io_puts: fn _ -> :ok end,
                 post_comment_fn: fn _, _, _ ->
                   flunk("should not post comment when continuing")
                 end
               )

      assert_receive {:interaction_ask, :pr_ai_description, ask_ctx}
      assert ask_ctx.pr_number == "42"
      assert ask_ctx.comment == AIDescription.default_rewrite_comment()
    end

    test "posts rewrite comment and stops review when user chooses to drop comment" do
      ctx = sample_ctx(pr_body: "Generated with Claude Code\nComprehensive refactoring.")
      custom_comment = "Please have a human rewrite this PR description."
      Process.put(:pr_ai_test_answer, {:answer, custom_comment})

      parent = self()

      post_fn = fn pr_num, body, cwd ->
        send(parent, {:posted_pr_comment, pr_num, body, cwd})
        {:ok, %{number: pr_num, url: ctx.pr_url}}
      end

      assert {:stop, :commented} ==
               AIDescription.check_before_review(ctx, nil,
                 io_puts: fn _ -> :ok end,
                 post_comment_fn: post_fn
               )

      assert_receive {:interaction_ask, :pr_ai_description, _}
      assert_receive {:posted_pr_comment, "42", ^custom_comment, "/tmp/repo"}
    end

    test "cancels review without posting when user denies" do
      ctx = sample_ctx(pr_body: "Generated with Claude Code")
      Process.put(:pr_ai_test_answer, :deny)

      assert {:stop, :cancelled} ==
               AIDescription.check_before_review(ctx, nil,
                 io_puts: fn _ -> :ok end,
                 post_comment_fn: fn _, _, _ -> flunk("should not post on cancel") end
               )
    end
  end

  describe "Interaction seam integration" do
    test "Interaction.kinds/0 includes :pr_ai_description and Policy fails closed" do
      assert :pr_ai_description in Interaction.kinds()
      assert Policy.ask(:pr_ai_description, %{cwd: "/nonexistent"}) == :deny

      assert Policy.ask(:pr_ai_description, %{policy: %{"pr_ai_description" => "approve"}}) ==
               :approve
    end

    test "TTY.classify_pr_ai_description_selection/2 classifies continue, drop, and cancel" do
      draft = AIDescription.default_rewrite_comment()

      assert TTY.classify_pr_ai_description_selection(
               "Continue with code review (Recommended)",
               draft
             ) == :approve

      assert TTY.classify_pr_ai_description_selection(
               "Drop comment asking for a human rewrite (and stop)",
               draft
             ) == {:answer, draft}

      assert TTY.classify_pr_ai_description_selection("Cancel review", draft) == :deny
    end
  end

  defp sample_ctx(overrides) do
    Map.merge(
      %{
        cwd: "/tmp/repo",
        pr_number: "42",
        pr_url: "https://github.com/Oeditus/yoke/pull/42",
        pr_title: "Improve parser",
        pr_body: "Fixes nil handling in parser.",
        pr_author: "alice",
        pr_author_is_bot: false
      },
      Map.new(overrides)
    )
  end
end
