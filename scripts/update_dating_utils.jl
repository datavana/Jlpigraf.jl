#
# Utility functions for updating dating properties and items
# Used by scripts/script_update_dating.jl
#

"""
    make_update_dataframe(type, df_new)

Build the patch dataframe for importing properties of the given type.
Add IRI fragments to existing entries.

Fetches the current properties of `type` from the database, fills their
missing `norm_iri` values using `epi_clean_irifragment(lemma)`, and appends
the rows of `df_new` that do not exist yet. Existing entries are detected
by comparing normalized fragments (`norm_iri`), so lemmas differing only
in case or spelling variants are not imported twice.

# Arguments
- `type`: The property type (e.g. "ec-datingreasons")
- `df_new`: A dataframe with a `lemma` column containing the lemmas to import

# Returns
A dataframe with the columns `id`, `lemma`, `norm_iri` and `propertytype`,
ready to be passed to `api_patch`.
"""
function make_property_patch_dataframe(type, df_new)
    unique!(df_new, :lemma)
    params = Dict("type" => type)
    df_current = fetch_table(db, "properties"; columns=["id", "lemma", "norm_iri", "propertytype"], params)

    # Add column :norm_iri, if missing
    if !("norm_iri" in names(df_current))
        insertcols!(
            df_current, 
            ncol(df_current), 
            :norm_iri => Vector{Union{String, Missing}}(missing, nrow(df_current)),
            after=true
        )
    end

    # Fill missing norm_iri
    transform!(df_current,
        [:lemma, :norm_iri] => ByRow((l, n) -> ismissing(n) ? epi_clean_irifragment(l) : n) => :norm_iri)

    id_list = [Jlpigraf.epi_create_iri("properties", type, lemma) for lemma in df_new[:, :lemma]]
    df_incoming = DataFrame(
        id = id_list,
        lemma = df_new[:, :lemma],
        norm_iri = [last(split(id_loop, "/")) for id_loop in id_list],
        propertytype = fill(type, nrow(df_new))
    )

    # avoid duplicates (compare by normalized fragment)    
    df_incoming = antijoin(df_incoming, df_current, on = :norm_iri)
    df_patch = vcat(df_current, df_incoming)    
    return df_patch
end

"""
    add_patch_items!(df_patch, df_sections, item_src, primary_type, secondary_type)

Add new item rows to `df_patch` for the given item of type `primary_type`.

The values of the `date_add` column are split into parts and for each part
an item of type `secondary_type` is created. The IRI fragment consists of
the section's `norm_iri` (or the cleaned section name) followed by "~" and
a running item number. If at least one part is found, the source item of
type `primary_type` is added to the patch as well.

`df_sections` contains the article's sections. It serves two purposes:
the section's `norm_iri` (or its cleaned `name`) provides the base of the
IRI fragment, and the `item_count` column holds the running item number
per section, so that fragments stay unique when an item yields several
parts or a section contains several items. The counter is updated in
place via a row view.
"""
function add_patch_items!(df_patch, df_sections, item_src, primary_type, secondary_type)
    itemgroup = "1"    
    articles_id = item_src[:articles_id]
    sections_id = item_src[:sections_id]
    date_value = coalesce(get(item_src, :date_value, missing), "")
    date_value = ismissing(date_value) ? date_value : string(date_value)
    date_add = coalesce(get(item_src, :date_add, missing), "")
    # The section's item counter is updated in `df_sections` (via a view).
    section_data = get_row(df_sections, :id, sections_id; view=true)
    reason_parts = strip.(split(date_add, [';', ',']))
    date_add_found_flag = false
    item_no = section_data[:item_count]
    for part in reason_parts
        if isempty(part)
            continue
        end
        item_no += 1
        date_add_found_flag = true
        section_iri = coalesce(section_data[:norm_iri], epi_clean_irifragment(section_data[:name]))
        fragment = string(section_iri, "~", item_no)
        itemtype = secondary_type
        id = epi_create_iri("items", itemtype, fragment)
        push!(df_patch, (id, articles_id, sections_id, itemtype, date_value, part, itemgroup))             
    end
    section_data[:item_count] = item_no
    # set itemgroup for item of type `primary_type`
    if date_add_found_flag
        id = item_src[:id]
        itemtype = primary_type
        push!(df_patch, (id, articles_id, sections_id, itemtype, date_value, date_add, itemgroup))
    end
end

"""
    get_patch_article(df_article, primary_type, secondary_type)

Build the patch dataframe for a single article.

Items of type `secondary_type` mark their sections as already processed:
the sections are excluded from the patch. For each item of type
`primary_type`, new items of type `secondary_type` are created
(see `add_patch_items!`).

# Returns
A dataframe with the columns `id`, `articles_id`, `sections_id`, `type`,
`date_value`, `date_add` and `itemgroup`.
"""
function get_patch_article(df_article, primary_type, secondary_type)    
    StringMayBe = Union{String, Missing}
    df_patch = DataFrame(
        [StringMayBe[] for i in 1:7],
        [:id, :articles_id, :sections_id, :type, :date_value, :date_add, :itemgroup]
    )
    df_exclude = DataFrame(sections_id = StringMayBe[])
    df_sections = subset(df_article, :table => ByRow(isequal("sections")))[:, [:id, :type, :name, :norm_iri]]
    insertcols!(df_sections, :item_count => 0)
    item_list = subset(
        df_article, 
        :table => ByRow(isequal("items")), 
        :type => ByRow(x -> x in (primary_type, secondary_type))
    )
    for item in eachrow(item_list)
        sections_id = item[:sections_id]
        if item[:type] == secondary_type
            push!(df_exclude, sections_id)
            continue
        end
        
        if item[:type] == primary_type
            add_patch_items!(df_patch, df_sections, item, primary_type, secondary_type)
        end
    end
    df_patch = antijoin(df_patch, df_exclude, on = :sections_id)
    return df_patch
end

"""
    evaluate_project(name, df_article_list)

Build the patch dataframe for all articles of a project by fetching
and evaluating each article.
"""
function evaluate_project(name, df_article_list)
    n_msg = 30
    article_count = 0
    df_patch = DataFrame()
    for row in eachrow(df_article_list)    
        article_count += 1
        if article_count % n_msg == 0
            @info "Reading article no. $(article_count)"
        end

        article_data = fetch_entity(db, row[:id])
        append!(df_patch, get_patch_article(article_data, "ec-dating", "ec-datingreasons"))
    end
    return df_patch
end
