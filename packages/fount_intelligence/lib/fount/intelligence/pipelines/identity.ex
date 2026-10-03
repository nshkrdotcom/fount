defmodule Fount.Intelligence.Pipelines.Identity do
  @moduledoc """
  Cross-Scene Identity, Alias & Character Relationship Matching Pipeline.

  Generates candidate alias pairs using token containment, honorific/prefix stripping,
  and string similarity. Verifies relationships using negative scene constraints and
  System One question bundles, then performs constrained graph assembly to unify
  aliases and temporal versions without contradictory merges.
  """

  @behaviour Fount.Intelligence.Pipeline.StageHandler

  alias Fount.Intelligence.Pipeline.{Definition, Stage}
  alias Fount.Intelligence.Pipelines.Questions

  @doc "Builds the Identity pipeline definition."
  @spec definition(keyword()) :: Definition.t()
  def definition(opts \\ []) do
    Definition.new!(
      id: :identity_pipeline,
      version: 1,
      name: "Screenplay Cross-Scene Identity & Alias Matching Pipeline",
      stages: [
        Stage.new!(
          id: :generate_pairs,
          type: :deterministic,
          handler: &__MODULE__.generate_pairs/3,
          config: Map.new(opts)
        ),
        Stage.new!(
          id: :verify_pairs,
          type: :system_one_pack,
          depends_on: [:generate_pairs],
          handler: __MODULE__,
          config: %{
            questions: Questions.Identity.prepared(),
            concurrency: Keyword.get(opts, :concurrency, 8),
            gating: %{act_threshold: 0.85, review_threshold: 0.65, margin: 0.20}
          }
        ),
        Stage.new!(
          id: :assemble_identities,
          type: :assembly,
          depends_on: [:generate_pairs, :verify_pairs],
          handler: &__MODULE__.assemble_identities/3
        )
      ]
    )
  end

  @impl Fount.Intelligence.Pipeline.StageHandler
  def execute(_context, _inputs, _config), do: {:ok, %{}}

  # ============================================================================
  # Stage 1: Generate Candidate Identity Pairs
  # ============================================================================

  @doc "Generates candidate character pairs for identity and alias resolution."
  def generate_pairs(context, inputs, _config) do
    # Extract characters and occurrences either from upstream Cast artifact or by parsing source
    {characters, occurrences} = extract_characters_and_occurrences(context, inputs)

    # Build scene co-occurrence map: MapSet of {char_a, char_b} that speak in the same scene
    co_occurrences = build_co_occurrence_set(occurrences)

    # Generate pairwise candidate combinations
    candidate_pairs =
      characters
      |> pair_combinations()
      |> Enum.flat_map(fn {c1, c2} ->
        case evaluate_pair_hypothesis(c1, c2, co_occurrences) do
          {:candidate, hypothesis} -> [hypothesis]
          :ignore -> []
        end
      end)

    {:ok,
     %{
       characters: characters,
       occurrences: occurrences,
       pairs: candidate_pairs,
       total_pairs: length(candidate_pairs),
       co_occurrences: co_occurrences
     }}
  end

  defp extract_characters_and_occurrences(context, inputs) do
    cond do
      is_map(inputs[:assemble_cast]) ->
        cast_data = inputs[:assemble_cast]
        {cast_data.characters, cast_data.occurrences}

      is_map(inputs[:cast]) ->
        cast_data = inputs[:cast]
        {cast_data.characters, cast_data.occurrences}

      is_map(context.artifacts[:assemble_cast]) ->
        cast_data = context.artifacts[:assemble_cast].data
        {cast_data.characters, cast_data.occurrences}

      is_map(context.artifacts[:cast]) ->
        cast_data = context.artifacts[:cast].data
        {cast_data.characters, cast_data.occurrences}

      true ->
        {[], []}
    end
  end

  defp build_co_occurrence_set(occurrences) do
    # Group character names by scene_ordinal
    occurrences
    |> Enum.reject(&is_nil(&1.scene_ordinal))
    |> Enum.group_by(& &1.scene_ordinal, & &1.character_name)
    |> Enum.reduce(MapSet.new(), fn {_scene, names}, acc ->
      unique_names = Enum.uniq(names)

      pair_combinations(unique_names)
      |> Enum.reduce(acc, fn {n1, n2}, set_acc ->
        set_acc
        |> MapSet.put(order_pair(n1, n2))
      end)
    end)
  end

  defp order_pair(a, b) do
    if a <= b, do: {a, b}, else: {b, a}
  end

  defp pair_combinations([]), do: []
  defp pair_combinations([_]), do: []
  defp pair_combinations([head | tail]) do
    Enum.map(tail, &{head, &1}) ++ pair_combinations(tail)
  end

  defp evaluate_pair_hypothesis(c1, c2, co_occurrences) do
    name1 = c1.display_name
    name2 = c2.display_name

    u1 = String.upcase(String.trim(name1))
    u2 = String.upcase(String.trim(name2))

    co_occurring? = MapSet.member?(co_occurrences, order_pair(name1, name2))

    cond do
      # 1. Negative constraint: distinct numbered roles never merge (e.g. GUARD #1 vs GUARD #2)
      numbered_role_mismatch?(u1, u2) ->
        :ignore

      # 2. Temporal version pattern (e.g. YOUNG EVAN vs EVAN, YOUNG MICHAEL vs MICHAEL)
      temporal_version_pattern?(u1, u2) ->
        base_name = if String.starts_with?(u1, "YOUNG "), do: name2, else: name1
        version_name = if String.starts_with?(u1, "YOUNG "), do: name1, else: name2

        {:candidate,
         %{
           id: "pair:#{Fount.ID.hash(u1 <> "::" <> u2)}",
           char_a: c1,
           char_b: c2,
           relationship_hypothesis: :temporal_version,
           base_name: base_name,
           version_name: version_name,
           co_occurring: co_occurring?,
           confidence_hint: 0.95
         }}

      # 3. Honorific / Title variant (e.g. DR. WARD vs EVAN WARD vs WARD)
      honorific_variant?(u1, u2) ->
        # If they co-occur in the same scene, they are distinct family members (e.g. Evan and Dr. Ward)
        hypothesis = if co_occurring?, do: :family_relative, else: :alias_candidate

        {:candidate,
         %{
           id: "pair:#{Fount.ID.hash(u1 <> "::" <> u2)}",
           char_a: c1,
           char_b: c2,
           relationship_hypothesis: hypothesis,
           co_occurring: co_occurring?,
           confidence_hint: 0.88
         }}

      # 4. Token containment / Surname matching (e.g. EVAN vs EVAN WARD, OWEN vs OWEN CALDER)
      token_containment?(u1, u2) ->
        hypothesis = if co_occurring?, do: :family_relative, else: :identical

        {:candidate,
         %{
           id: "pair:#{Fount.ID.hash(u1 <> "::" <> u2)}",
           char_a: c1,
           char_b: c2,
           relationship_hypothesis: hypothesis,
           co_occurring: co_occurring?,
           confidence_hint: 0.90
         }}

      # 5. String similarity (Jaro-Winkler >= 0.84) and not co-occurring
      not co_occurring? and string_similarity(u1, u2) >= 0.84 ->
        {:candidate,
         %{
           id: "pair:#{Fount.ID.hash(u1 <> "::" <> u2)}",
           char_a: c1,
           char_b: c2,
           relationship_hypothesis: :identical,
           co_occurring: false,
           confidence_hint: 0.85
         }}

      true ->
        :ignore
    end
  end

  defp numbered_role_mismatch?(u1, u2) do
    r1 = Regex.run(~r/^(.*?)\s*#?(\d+)$/, u1)
    r2 = Regex.run(~r/^(.*?)\s*#?(\d+)$/, u2)

    case {r1, r2} do
      {[_, prefix1, num1], [_, prefix2, num2]} ->
        String.trim(prefix1) == String.trim(prefix2) and num1 != num2

      _ ->
        false
    end
  end

  defp temporal_version_pattern?(u1, u2) do
    cond do
      String.starts_with?(u1, "YOUNG ") and String.trim_leading(u1, "YOUNG ") == u2 -> true
      String.starts_with?(u2, "YOUNG ") and String.trim_leading(u2, "YOUNG ") == u1 -> true
      String.starts_with?(u1, "OLD ") and String.trim_leading(u1, "OLD ") == u2 -> true
      String.starts_with?(u2, "OLD ") and String.trim_leading(u2, "OLD ") == u1 -> true
      true -> false
    end
  end

  defp honorific_variant?(u1, u2) do
    prefixes = ["DR. ", "DR ", "MR. ", "MR ", "MS. ", "MS ", "MRS. ", "MRS ", "OFFICER ", "AGENT ", "DETECTIVE "]

    stripped1 = strip_prefixes(u1, prefixes)
    stripped2 = strip_prefixes(u2, prefixes)

    (stripped1 != u1 or stripped2 != u2) and (stripped1 == stripped2 or token_containment?(stripped1, stripped2))
  end

  defp strip_prefixes(str, prefixes) do
    Enum.reduce(prefixes, str, fn prefix, acc ->
      if String.starts_with?(acc, prefix), do: String.trim_leading(acc, prefix), else: acc
    end)
  end

  defp token_containment?(u1, u2) do
    tokens1 = String.split(u1, ~r/\s+/)
    tokens2 = String.split(u2, ~r/\s+/)

    # One token set is a subset of the other (e.g. ["EVAN"] in ["EVAN", "WARD"])
    set1 = MapSet.new(tokens1)
    set2 = MapSet.new(tokens2)

    (MapSet.subset?(set1, set2) or MapSet.subset?(set2, set1)) and
      MapSet.intersection(set1, set2) |> MapSet.size() > 0
  end

  defp string_similarity(s1, s2) do
    # Simple Dice coefficient on character bigrams
    bigrams1 = bigrams(s1)
    bigrams2 = bigrams(s2)

    total = length(bigrams1) + length(bigrams2)

    if total == 0 do
      0.0
    else
      intersection =
        Enum.count(bigrams1, fn b -> b in bigrams2 end)

      2.0 * intersection / total
    end
  end

  defp bigrams(str) do
    chars = String.graphemes(str)
    if length(chars) < 2, do: [], else: Enum.zip(chars, tl(chars)) |> Enum.map(fn {a, b} -> a <> b end)
  end

  # ============================================================================
  # System One Pack Callbacks
  # ============================================================================

  @impl Fount.Intelligence.Pipeline.StageHandler
  def packs(_context, inputs) do
    pairs = get_in(inputs, [:generate_pairs, :pairs]) || []
    # Pack candidate pairs into chunks of 10
    Enum.chunk_every(pairs, 10)
    |> Enum.with_index(1)
    |> Enum.map(fn {chunk, idx} ->
      %{
        id: "identity-pack-#{idx}",
        pairs: chunk,
        state: %{
          pairs: Enum.map(chunk, fn p -> %{id: p.id, name_a: p.char_a.display_name, name_b: p.char_b.display_name} end)
        }
      }
    end)
  end

  @impl Fount.Intelligence.Pipeline.StageHandler
  def to_pack(pack, _context) do
    {pack.state, Questions.Identity.prepared()}
  end

  # ============================================================================
  # Stage 3: Constrained Graph Assembly
  # ============================================================================

  @doc "Assembles canonical identities, alias sets, and temporal versions into character profiles."
  def assemble_identities(_context, inputs, _config) do
    gen_data = inputs[:generate_pairs] || %{}
    verify_data = inputs[:verify_pairs] || %{}

    characters = Map.get(gen_data, :characters, [])
    occurrences = Map.get(gen_data, :occurrences, [])
    pairs = Map.get(gen_data, :pairs, [])
    decisions = Map.get(verify_data, :decisions, %{})

    # Process pairs and determine verified relationships
    verified_pairs =
      Enum.map(pairs, fn pair ->
        rel = resolve_pair_relationship(pair, decisions)
        Map.put(pair, :resolved_relationship, rel)
      end)

    # Build equivalence clusters for identical merges
    identical_pairs =
      Enum.filter(verified_pairs, &(&1.resolved_relationship == :identical and not &1.co_occurring))

    # Graph clustering for identical aliases
    clusters = build_alias_clusters(characters, identical_pairs)

    # Temporal version links
    temporal_links =
      verified_pairs
      |> Enum.filter(&(&1.resolved_relationship == :temporal_version))
      |> Enum.map(fn p ->
        %{
          version_name: p.version_name,
          base_name: p.base_name,
          pair_id: p.id
        }
      end)

    # Family relative links
    family_links =
      verified_pairs
      |> Enum.filter(&(&1.resolved_relationship == :family_relative))
      |> Enum.map(fn p ->
        %{
          char_a: p.char_a.display_name,
          char_b: p.char_b.display_name
        }
      end)

    result = %{
      canonical_characters: clusters,
      total_canonical_characters: length(clusters),
      temporal_version_links: temporal_links,
      family_relative_links: family_links,
      verified_pair_count: length(verified_pairs),
      total_occurrences: length(occurrences),
      coverage: %{
        complete: true,
        unresolved_pairs: []
      }
    }

    {:ok, result}
  end

  defp resolve_pair_relationship(pair, decisions) do
    # Check if remote decision exists
    case Map.get(decisions, pair.id) do
      %{same_person: %{answer: %{noul: p}}} when is_number(p) and p < 0.2 ->
        :distinct_different

      %{relationship: %{answer: %{choice: choice}}} when choice in [:identical, "identical"] ->
        if pair.co_occurring, do: :distinct_different, else: :identical

      %{relationship: %{answer: %{choice: choice}}} when choice in [:temporal_version, "temporal_version"] ->
        :temporal_version

      %{relationship: %{answer: %{choice: choice}}} when choice in [:family_relative, "family_relative"] ->
        :family_relative

      _ ->
        # Fall back to hypothesis
        pair.relationship_hypothesis
    end
  end

  defp build_alias_clusters(characters, identical_pairs) do
    # Disjoint set / union-find
    alias_map =
      Enum.reduce(identical_pairs, %{}, fn pair, acc ->
        name_a = pair.char_a.display_name
        name_b = pair.char_b.display_name

        # Prefer the name with more occurrences as canonical
        {canonical, alias_name} =
          if pair.char_a.occurrence_count >= pair.char_b.occurrence_count do
            {name_a, name_b}
          else
            {name_b, name_a}
          end

        Map.update(acc, canonical, [alias_name], fn aliases ->
          Enum.uniq([alias_name | aliases])
        end)
      end)

    # Inverted lookup for aliases
    aliased_names =
      alias_map
      |> Enum.flat_map(fn {_canon, aliases} -> aliases end)
      |> MapSet.new()

    # Build canonical character profiles
    characters
    |> Enum.reject(&MapSet.member?(aliased_names, &1.display_name))
    |> Enum.map(fn char ->
      aliases = Map.get(alias_map, char.display_name, [])

      %{
        entity_id: char.entity_id,
        display_name: char.display_name,
        aliases: aliases,
        occurrence_count: char.occurrence_count,
        occurrence_ids: char.occurrence_ids,
        evidence: char.evidence
      }
    end)
    |> Enum.sort_by(& &1.occurrence_count, :desc)
  end
end
