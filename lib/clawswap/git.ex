defmodule Clawswap.Git do
  @moduledoc """
  What the watcher knows about branches: the remote's heads (from git, with your usual credentials) and,
  when a GitHub token is available, the open pull requests (`Clawswap.GitHub`), for their titles and to
  leave out branches that are merged or abandoned.
  """

  alias Clawswap.Run

  def git(root, args), do: Run.capture("git", args, cwd: root)
  def git!(root, args), do: Run.capture!("git", args, cwd: root)

  def repo_root(cwd) do
    case git(cwd, ["rev-parse", "--show-toplevel"]) do
      {:ok, out} -> {:ok, String.trim(out)}
      {:error, _} -> {:error, "Not in a git checkout"}
    end
  end

  @doc """
  Where clawswap keeps its per-checkout state: inside .git, so it is never committed and needs no
  .gitignore entry (worktrees get their own).
  """
  def git_path(root, name) do
    path = String.trim(git!(root, ["rev-parse", "--git-path", name]))
    Path.expand(path, root)
  end

  @doc "origin's default branch (what origin/HEAD points at), else main or master, whichever origin has."
  def default_base(root) do
    case git(root, ["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"]) do
      {:ok, head} when head != "" ->
        head |> String.trim() |> String.replace_prefix("origin/", "")

      _ ->
        Enum.find(["main", "master"], "main", &match?({:ok, _}, git(root, ["rev-parse", "--verify", "--quiet", "refs/remotes/origin/#{&1}"])))
    end
  end

  # A fetch that would ask for something (a password, a key's passphrase, whether to trust a host) or
  # hangs on the network gives up instead: it runs in the background, where nobody answers, and the
  # refresh (and any switch or pull waiting on it, shown as "Fetching") would wait on it for ever.
  @fetch_timeout_ms 60_000

  @doc "Fetches origin, never waiting for a prompt and giving up after a minute: `{:ok, _}` or `{:error, message}`."
  def fetch_origin(root, opts \\ []) do
    Run.capture("git", ["fetch", "--prune", "--quiet", "origin"],
      cwd: root,
      env: non_interactive_env(root),
      timeout: Keyword.get(opts, :timeout, @fetch_timeout_ms)
    )
  end

  @doc """
  Environment that makes git fail rather than prompt: no terminal prompt for HTTPS credentials (nor Git
  Credential Manager's), and ssh in batch mode (ssh-agent keys still work), keeping any ssh command the
  user set.
  """
  def non_interactive_env(root) do
    https = [{"GIT_TERMINAL_PROMPT", "0"}, {"GCM_INTERACTIVE", "never"}]

    ssh =
      cond do
        command = present(System.get_env("GIT_SSH_COMMAND")) -> command
        present(System.get_env("GIT_SSH")) -> nil
        true -> core_ssh_command(root) || "ssh"
      end

    if ssh, do: [{"GIT_SSH_COMMAND", ssh <> " -o BatchMode=yes -o ConnectTimeout=20"} | https], else: https
  end

  defp core_ssh_command(root) do
    case git(root, ["config", "--get", "core.sshCommand"]) do
      {:ok, out} -> present(String.trim(out))
      _ -> nil
    end
  end

  defp present(value) when value in [nil, ""], do: nil
  defp present(value), do: value

  @doc "origin's branches, newest commit first: `[%{branch, sha, date}]`."
  def remote_branches(root) do
    root
    |> git!(["for-each-ref", "--sort=-committerdate", "--format=%(refname:strip=3)%09%(objectname)%09%(committerdate:iso-strict)", "refs/remotes/origin"])
    |> String.split("\n", trim: true)
    |> Enum.map(fn line ->
      [branch, sha, date] = String.split(line, "\t")
      %{branch: branch, sha: sha, date: date}
    end)
    |> Enum.reject(&(&1.branch == "HEAD"))
  end

  @doc """
  The Claude Code session that wrote `branch` on origin, from the `Claude-Session:` trailer of its newest
  commit (not in `base`) that has one, or nil.
  """
  def claude_session(root, branch, base) do
    range = if branch == base, do: ["origin/#{branch}"], else: ["origin/#{base}..origin/#{branch}"]

    case git(root, ["log", "-50", "--format=%(trailers:key=Claude-Session,valueonly)"] ++ range ++ ["--"]) do
      {:ok, out} -> out |> String.split("\n", trim: true) |> Enum.map(&String.trim/1) |> Enum.find(&String.starts_with?(&1, "https://claude.ai/"))
      {:error, _} -> nil
    end
  end

  @doc "origin's branches whose commits are all in origin's base branch."
  def merged_branches(root, base) do
    case git(root, ["branch", "-r", "--merged", "origin/#{base}", "--format=%(refname:strip=3)"]) do
      {:ok, out} -> out |> String.split("\n", trim: true) |> MapSet.new()
      {:error, _} -> MapSet.new()
    end
  end

  def current_branch(root) do
    %{branch: String.trim(git!(root, ["rev-parse", "--abbrev-ref", "HEAD"])), sha: head(root)}
  end

  def head(root), do: String.trim(git!(root, ["rev-parse", "HEAD"]))

  @doc "HEAD's commit, or nil when there's none yet (or git can't say)."
  def head_or_nil(root) do
    case git(root, ["rev-parse", "--verify", "--quiet", "HEAD"]) do
      {:ok, sha} -> String.trim(sha)
      {:error, _} -> nil
    end
  end

  # What git leaves in .git while it's part way through changing the checkout.
  @busy ~w(index.lock HEAD.lock MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG rebase-merge rebase-apply)

  @doc "The paths that are there while git is part way through changing the checkout (a merge, a rebase...)."
  def busy_paths(root), do: Enum.map(@busy, &git_path(root, &1))

  @doc """
  Whether HEAD moved from `from` to `to` only by commits made in the checkout (`git commit`, `--amend`), which
  change no file: the reflog's moves since `from` were all commits. False when it can't tell.
  """
  def only_commits?(root, from, to) do
    with {:ok, out} <- git(root, ["reflog", "-n", "50", "--format=%H %gs", "HEAD"]),
         [{^to, _} | _] = moves <- out |> String.split("\n", trim: true) |> Enum.map(&reflog_entry/1),
         {since, [_ | _]} <- Enum.split_while(moves, fn {sha, _} -> sha != from end) do
      Enum.all?(since, fn {_, message} -> message =~ ~r/^commit( \((amend|initial)\))?:/ end)
    else
      _ -> false
    end
  end

  defp reflog_entry(line) do
    case String.split(line, " ", parts: 2) do
      [sha, message] -> {sha, message}
      [sha] -> {sha, ""}
    end
  end

  @doc """
  Tracked files with changes (untracked ones don't stop a checkout unless they'd be overwritten, and git
  says so then).
  """
  def dirty?(root), do: String.trim(git!(root, ["status", "--porcelain", "--untracked-files=no"])) != ""

  @doc "The checkout's branch on origin, and how many commits it is ahead of the checkout, or nil."
  def upstream(root, branch) do
    with {:ok, sha} <- git(root, ["rev-parse", "--verify", "--quiet", "refs/remotes/origin/#{branch}"]) do
      sha = String.trim(sha)
      %{sha: sha, behind: root |> git!(["rev-list", "--count", "HEAD..#{sha}"]) |> String.trim() |> String.to_integer()}
    else
      _ -> nil
    end
  end

  @doc "The paths that differ between two commits."
  def changed(root, from, to) do
    case git(root, ["diff", "--name-only", from, to]) do
      {:ok, out} -> {:ok, String.split(out, "\n", trim: true)}
      error -> error
    end
  end

  @doc "owner/name of origin on GitHub, or nil."
  def github_repo(root) do
    with {:ok, url} <- git(root, ["remote", "get-url", "origin"]),
         [_, repo] <- Regex.run(~r{github\.com[:/]([^/]+/[^/]+?)(?:\.git)?$}, String.trim(url)) do
      repo
    else
      _ -> nil
    end
  end

  @doc """
  Why `branch_list/1` came out empty, for the page to say instead of showing nothing: no origin remote,
  origin with no branches here (`fetch` is the last fetch's result: its error, when it failed, says why),
  or, with PR info, no base branch on origin and no open PRs. nil when origin has branches.
  """
  def empty_reason(root, base, opts \\ []) do
    remote = Keyword.get_lazy(opts, :remote, fn -> remote_branches(root) end)
    fetch = opts[:fetch]

    case git(root, ["remote", "get-url", "origin"]) do
      {:error, _} ->
        "No branches to list: this checkout has no origin remote. Add one with git remote add origin <url>."

      {:ok, url} ->
        url = String.trim(url)
        not_github = if github_repo(root), do: "", else: " (origin isn't on GitHub, so every branch it has is listed)"

        cond do
          remote == [] and match?({:error, _}, fetch) ->
            {:error, message} = fetch
            "No branches to list: git fetch origin (#{url}) failed: #{String.trim(message)}"

          remote == [] ->
            "No branches to list: origin (#{url}) has no branches#{not_github}. Push one, or run git fetch origin."

          not Enum.any?(remote, &(&1.branch == base)) ->
            "No branches to list: origin has no #{base} branch, and none of its branches has an open PR. Set base in the config to one of its branches."

          true ->
            nil
        end
    end
  end

  @doc """
  The list the keys show: the base branch first, then the others by their newest commit, newest first.
  With PR info that's the open PRs' branches; without it, every branch. The current branch is always in
  it. `remote` comes newest commit first (as `remote_branches/1` gives it). `merged`: the branches whose
  every commit is already in the base branch. `short_name` gives each entry the name keys show.
  """
  def branch_list(opts) do
    remote = Keyword.fetch!(opts, :remote)
    base = Keyword.fetch!(opts, :base)
    pulls = opts[:pulls]
    current = opts[:current]
    merged = opts[:merged] || MapSet.new()
    short_name = opts[:short_name] || (& &1)

    by_name = Map.new(remote, &{&1.branch, &1})

    rest =
      remote
      |> Enum.map(& &1.branch)
      |> Enum.filter(&(&1 != base and (is_nil(pulls) or Map.has_key?(pulls, &1) or &1 == current)))

    [base | rest]
    |> Enum.filter(&Map.has_key?(by_name, &1))
    |> Enum.map(fn branch ->
      %{branch: branch, short: short_name.(branch), sha: by_name[branch].sha, date: by_name[branch].date}
      |> then(&if(branch != base and MapSet.member?(merged, branch), do: Map.put(&1, :merged, true), else: &1))
      |> then(&if(pulls && pulls[branch], do: Map.put(&1, :pr, pulls[branch]), else: &1))
    end)
  end
end
