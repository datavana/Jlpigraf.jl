#
# Functions for fetching data from Epigraf
#

"""    
    api_fetch(db, table; params = Dict{String, String}(), maxpages = 1, silent = nothing)

Fetch entity data such as articles, projects or properties from the API

Returns all data belonging to all entities matched by the params.
The procedure corresponds to calling the index action
with the columns parameter set to 0 in the Epigraf interface.

Arguments:
- table: The table name (e.g. "articles")
- params: A named list of query params
- db: The database name
- maxpages: Maximum number of pages to request. Set to 1 for non-paginated tables.
"""
function api_fetch(db, table; params = Dict{String, String}(), maxpages = 1, silent::Union{Nothing, Bool} = nothing)
    # Fall back to the environment if no silent parameter is given
    if isnothing(silent)
        silent = get(ENV, "EPI_SILENT", "false") === "true"
    end

    params["columns"] = "0"
    params["idents"] = "id"
    df = api_table(db, table, params, maxpages=maxpages, silent=silent)
    if !isempty(df)
        df[!, table] .= [match(r"^[a-z]+", id).match for id in df.id]
        df[!, :database] .= db
        df = unique(df)
        move_cols_to_front!(df, ["database", "table", "type", "id"])
    end
    return df
end

"""
    db_fetch(table, params = Dict{String, Any}(), db = nothing)

Fetch entity data such as articles, projects or properties using direct database access

Returns all data belonging to all entities matched by the params.

Arguments:
- table: The table name (e.g. "articles")
- params: A named list of query conditions
- db: The database name
"""
function db_fetch(table, params = Dict{String, Any}(), db = nothing)    
    df_root = db_table(table, params, db = db, compact = true)    
    df = df_root

    if (table == "articles") && (nrow(df_root) > 0)
        df_root[!, :project] .= df_root.projects_id
        df_root[!, :projects_id] .= nothing

        df[!, :project] .= df.projects_id
        df[!, :projects_id] .= nothing

        df_sections = db_table("sections", Dict("articles_id" => df_root.id), db = db, compact = true)
        df = vcat(df, df_sections; cols = :union)

        df_items = db_table("items", Dict("articles_id" => df_root.id), db = db, compact = true)
        df_items[!, :property] .= df_items.properties_id
        df_items[!, :properties_id] .= nothing
        df = vcat(df, df_items; cols = :union)

        items_props = df_items[.!ismissing.(df_items.property), :property]        
        if length(items_props) > 0
            df_props = db_table("properties", Dict("id" => items_props), db = db, compact = true)
            df = vcat(df, df_props; cols = :union)
        end

        df_footnotes = db_table("footnotes", Dict("root_tab" => "articles", "root_id" => df_root.id), db = db, compact = true)
        df = vcat(df, df_footnotes; cols = :union)

        df_links = db_table("links", Dict("root_tab" => "articles", "root_id" => df_root.id), db = db, compact = true)
        df = vcat(df, df_links; cols = :union)

        props_cond(a, b) = !ismissing(a) && !ismissing(b) && b == "properties"
        # links_props = filter(row -> row.to_tab === "properties" && !ismissing(row.to_id), df_links)
        links_props = subset(df_links, [:to_id, :to_tab] => ByRow(props_cond))
        if nrow(links_props) > 0
            df_props = db_table("properties", Dict("id" => links_props.to_id), db = db, compact = true)
            df = vcat(df, df_props; cols = :union)
        end

        df_projects = db_table("projects", Dict("id" => df_root.project), db = db, compact = true)
        df = vcat(df, df_projects; cols = :union)
    end

    df = drop_empty_columns(df)
    move_cols_to_front!(df, ["database", "table", "type", "id"])
    return df
end

"""
    fetch_table(db, table; columns = [], params = Dict(), maxpages = 1)

Fetch tables such as articles, projects or properties

Returns a row with defined columns for each record matched by the params.
The procedure corresponds to calling the index action in the Epigraf interface.

Arguments:
- table: The table name (e.g. "articles")
- columns: A vector of column names.
- params: A named list of query params. For the table "properties",
  the property type is required as a URL path segment: set params["type"] (e.g. "objecttypes").
- db: The database name
- maxpages: Maximum number of pages to request. Set to 1 for non-paginated tables.
"""
function fetch_table(db, table; columns = Union{String, Symbol}[], params = Dict(), maxpages = 1)
    # Properties are addressed by type in the URL: properties/{type}/...
    if table == "properties"
        type = get(params, "type", nothing)
        if isnothing(type) || (type isa AbstractString && isempty(strip(type)))
            throw(ErrorException(
                "Fetching the table \"properties\" requires the property type. " *
                "Set params[\"type\"], e.g. params = Dict(\"type\" => \"objecttypes\")."))
        end
        endpoint = string("properties/index/", string(type))
    else
        endpoint = table
    end

    columns = unique(vcat(["id"], String.(columns)))
    columns_str = join(columns, ",")
    params["columns"] = columns_str
    params["idents"] = "id"
    return api_table(db, endpoint, params; maxpages = maxpages)
end

"""
    fetch_entity(db, ids;params = Dict(), silent = nothing)

Fetch entities such as single articles, projects or properties

Returns all data belonging to the entity identified by ID.
The procedure corresponds to calling the view action in the Epigraf interface.

Arguments:
- db: The database name.
- ids: A vector of strings with IDs as returned by fetch_table, e.g. articles-1.
         Alternatively, provide a dataframe or a dataframe row containing the IDs in the id-column.
         So you can chain fetch_articles() and fetch_entity()
- params: A named list of query params

- silent: Whether to output a progress bar. Set to `true` or `false` to override
  the `EPI_SILENT` environment variable; leave `nothing` (default) to use it.
"""
function fetch_entity(db, ids::Vector{T}; params = Dict{String, Any}(), maxpages=1, silent::Union{Nothing, Bool} = nothing) where T<:AbstractString

    # Fall back to the environment if no silent parameter is given
    if isnothing(silent)
        silent = get(ENV, "EPI_SILENT", "false") === "true"
    end

    if !isnothing(db)
        check_is_db(db)
    end
    
    if length(ids) == 0
        data = to_epitable(DataFrame(), Dict("params" => params))
        return data
    else 
        if !silent
            println("Fetching data...")
        end
        data = DataFrame()

        for id in ids
            data = vcat(data, fetch_entity(db, id; params=params, maxpages=maxpages, silent=silent); cols=:union)
        end

        return data
    end
    
end

# extract ids from a data frame or a data frame row
function fetch_entity(db, df_id::Union{DataFrame, DataFrameRow}; params = Dict{String, Any}(), maxpages = 1, silent::Union{Nothing, Bool} = nothing)
    return fetch_entity(db, df_id.id; params, maxpages = maxpages, silent=silent)
end

function fetch_entity(db, full_id::T; params = Dict{String, Any}(), maxpages = 1, silent::Union{Nothing, Bool} = nothing) where T<:AbstractString
    check_is_id(full_id)
    id_parts = split(full_id, "-")
    table = id_parts[1]
    id = id_parts[2]

    data = api_table(db, string(table, "/view/", id), params; maxpages = maxpages, silent = silent)
    split_col!(data, :id, "-", ["table", "row"])
    return to_epitable(data)
end


