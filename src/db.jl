#
# Functions for direct database access
# TODO document the usage of cond, e.g. `"IS" => missing`, not `"IS" => "NULL"` 
#

# Conditionally load database packages
global MARIADB_AVAILABLE = true
try
    using MySQL
catch e
    global MARIADB_AVAILABLE = false
end

global DBINTERFACE_AVAILABLE = true
try
    using DBInterface
catch e
    global DBINTERFACE_AVAILABLE = false
end

"""
    db_setup(; host = "localhost", port = 3306, username = "root", password = "root", database = "")

Save database connection settings to environment variables.
Environment variables are prefixed with "epi_" and used in db_connect()
to establish the connection.

# Arguments
- `host`: Database host
- `port`: Database port
- `username`: Database username
- `password`: Database password
- `database`: Default database name
"""
function db_setup(; host = "localhost", port = 3306, username = "root", password = "root", database = "")
    ENV["epi_host"] = host
    ENV["epi_port"] = string(port)
    ENV["epi_username"] = username
    ENV["epi_password"] = password
    if !isempty(database)
        ENV["epi_dbname"] = database
    end
end

"""
    db_connect(db = nothing)

Get a connection to a database

Before you can use this function, call db_setup once
to set the connection parameters.
All parameters are stored in the environment.

# Arguments
- `db`: Name of the database as string.
       Leave empty to use the database name from the environment settings.

# Returns
- A database connection object
"""
function db_connect(db = nothing)
    if !@isdefined(MARIADB_AVAILABLE) || MARIADB_AVAILABLE == false
        throw(ErrorException("MariaDB package is required for database connectivity. Please install it with: import Pkg; Pkg.add(\"MariaDB\")"))
    end
    
    if isnothing(db)
        db = get(ENV, "epi_dbname", nothing)
    end

    if isnothing(db)
        throw(ErrorException("Database is not specified"))
    end

    host = get(ENV, "epi_host", "localhost")
    port = parse(Int, get(ENV, "epi_port", "3306"))
    username = get(ENV, "epi_username", "root")
    password = get(ENV, "epi_password", "root")    

    con = DBInterface.connect(MySQL.Connection, host, username, password; db = db, port = port)
    if isnothing(con) 
        throw(ErrorException("Could not connect to $(db)"))
    end

    return con        
end

function db_connect(f::Function, db = nothing; kwargs...)
    con = db_connect(db; kwargs...)
    try
        return f(con)
    finally
        DBInterface.close(con)
    end 
end


function db_close(con)
    return DBInterface.close(con)
end    


"""
    db_name(con)

Get the database name from a connection object

# Arguments
- `con`: A connection object

# Returns
- The database name as string
"""
function db_name(con)
    if !@isdefined(MARIADB_AVAILABLE) || MARIADB_AVAILABLE == false
        throw(ErrorException("MariaDB package is required. Please install it with: import Pkg; Pkg.add(\"MariaDB\")"))
    end
    return getproperty(con, :db)::String
end

"""
    db_databases(; epi = false)

Get list of all databases

# Arguments
- `epi`: Only keep databases with the epi-prefix

# Returns
- A DataFrame with database names
"""
function db_databases(; epi = false)
    if !@isdefined(MARIADB_AVAILABLE) || MARIADB_AVAILABLE == false
        throw(ErrorException("MariaDB package is required for database operations. Please install it with: import Pkg; Pkg.add(\"MariaDB\")"))
    end
    if !@isdefined(DBINTERFACE_AVAILABLE) || DBINTERFACE_AVAILABLE == false
        throw(ErrorException("DBInterface package is required for database operations. Please install it with: import Pkg; Pkg.add(\"DBInterface\")"))
    end
    
    con = db_connect()
    
    # Show databases query
    dbs = DBInterface.execute(con, "SHOW DATABASES;") |> DataFrame
    
    DBInterface.disconnect(con)

    if epi
        dbs = filter(:Database => d -> startswith(d, "epi_"), dbs)
    end

    return dbs
end

"""
    db_condition(table, field, value)

Construct filter conditions for the db_table() function

# Arguments
- `table`: Table name. Leave empty (nothing) to omit the table prefix.
- `field`: Field name
- `value`: A single value, a vector of strings or a vector of integers

# Returns
- A SQL condition string
"""
function db_condition(table, field, value)
    # Preprocess value(s) for SQL

    # If items in list are numeric --> collapse without quotes
    if !isempty(value) && all(x -> x isa Number, value)
        value_str = "(" * join(string.(value), ",") * ")"
    # If items in list are characters --> collapse with quotes
    elseif !isempty(value) && all(x -> x isa AbstractString, value)
        value_str = "('" * join(value, "','") * "')"
    else
        value_str = string(value)
    end

    # Create statement of type "col in list"
    if !isnothing(table)
        field = string(table) * "." * string(field)
    else
        field = string(field)
    end

    statement = string(field) * " in " * value_str
    return statement
end

"""
    db_table(table, cond = Dict{String, Any}(); deleted = false, compact = false, db = nothing)

Get data from a database table

# Arguments
- `table`: Table name
- `cond`: The query conditions. Either a Dict or a vector of pairs
  `field => value`. The value is a plain value (operator `"="`), a vector
  of values (operator `in`) or a pair `"op" => value`, whose first element
  is used as the SQL operator (e.g. `"like"`). All conditions are combined
  with AND.
- `deleted`: Deleted records are skipped by default. Set to true, to get all records.
- `compact`: Whether to rename types columns to `type` and to add a `table` and a `database` column.
- `db`: A connection object or the database name (string).

# Returns
- A DataFrame with the query results
"""
function db_table(table::T, cond = Dict{String, Any}(); deleted = false, compact = false, db = nothing) where T<:AbstractString
    if !@isdefined(MARIADB_AVAILABLE) || MARIADB_AVAILABLE == false
        throw(ErrorException("MariaDB package is required for database operations. Please install it with: import Pkg; Pkg.add(\"MariaDB\")"))
    end
    if !@isdefined(DBINTERFACE_AVAILABLE) || DBINTERFACE_AVAILABLE == false
        throw(ErrorException("DBInterface package is required for database operations. Please install it with: import Pkg; Pkg.add(\"DBInterface\")"))
    end

    # Check if db is character --> open db connection
    if db isa DBInterface.Connection
        con = db
        close_connection = false
    else
        con = db_connect(db)
        close_connection = true
    end


    # Normalize conditions to a vector of pairs field => value
    cond_entries = db_normalize_cond(cond)

    # Filter deleted rows
    if !deleted
        push!(cond_entries, "deleted" => "0")
    end

    # Construct SQL
    sql = db_build_sql(;
        table = table,
        select_parts = ["*"],
        where_parts = db_condition_parts(cond_entries))

    # Get table
    df = DBInterface.execute(con, sql) |> DataFrame

    # Set UTF-8 encoding for character columns
    for col in names(df)
        if eltype(df[!, col]) <: AbstractString
            df[!, col] = [x isa String ? x : "" for x in df[!, col]]
        end
    end

    if close_connection
        DBInterface.close(con)
    end

    if compact
        df[!, :table] .= table
        df[!, :database] .= isnothing(db) ? get(ENV, "epi_dbname", "") : (db isa AbstractString ? db : "")

        typecol = [col for col in names(df) if occursin(r"^[a-z]+type$" , string(col))]
        if length(typecol) == 1
            df[!, :type] = df[!, typecol[1]]
            select!(df, Not(typecol[1]))
        end
    end

    return df
end


"""
    sql_cond(field::S1, value::S2; op="=") where {S1<:AbstractString, S2<:AbstractString}
    sql_cond(field::S, value::T) where {S<:AbstractString, T<:Vector{Any}}

Return a string that can be part of an SQL-condition
"""
function sql_cond(field::S, value::T; op=" = ") where {S<:AbstractString, T<:Any}
    return "(" * field * op * sql_decorate(value) * ")"
end

function sql_cond(field::S, value_list::T) where {S<:AbstractString, T<:Vector{<:Any}}    
    return "(" * field * " in (" * join(sql_decorate.(value_list), ", ") * "))"
end

# sql_decorate(v::Any) = "'" * string(v) * "'" # obsolete?
sql_decorate(v::Union{Nothing, Missing}) = "NULL"
sql_decorate(v::Integer) = string(v)
sql_decorate(v::AbstractString) = "'" * replace(v, "'" => "''") * "'"

# Allowed operators in db_table conditions
const SQL_CONDITION_OPS = ("=", "!=", "<", ">", "<=", ">=", "like", "is", "is not")

"""
    db_normalize_cond(cond)

Normalize query conditions to a vector of pairs `field => value`.

The conditions may be given as a Dict or as a vector of pairs.
"""
function db_normalize_cond(c)
    if c isa AbstractDict
        return Pair{String, Any}[Pair(k, v) for (k, v) in c]
    elseif c isa AbstractVector
        return Pair{String, Any}[Pair(e.first, e.second) for e in c]
    else
        throw(ArgumentError("Conditions must be a Dict or a vector of pairs."))
    end
end

"""
    db_condition_parts(cond_entries, table = "")

Build the WHERE parts for the given conditions using `sql_cond`.

# Arguments
- `cond_entries`: A vector of pairs `field => value` as returned by
  `db_normalize_cond`. The value is a plain value (operator `"="`), a vector
  of values (operator `in`) or a pair `"op" => value`, whose first element
  is used as the SQL operator (e.g. `"like"`).
- `table`: If not empty, used as prefix for the field names.

# Returns
- A vector of SQL condition strings.
"""
function db_condition_parts(cond_entries, table = "")
    parts = String[]
    for entry in cond_entries
        field, value = entry
        field = isempty(table) ? string(field) : table * "." * string(field)
        if value isa Pair
            op = lowercase(string(value.first))
            op in SQL_CONDITION_OPS || throw(ArgumentError("Unsupported SQL operator: $(value.first)"))
            push!(parts, sql_cond(field, value.second; op = " " * op * " "))
        elseif value isa AbstractVector
            push!(parts, sql_cond(field, collect(Any, value)))
        else
            push!(parts, sql_cond(field, value))
        end
    end
    return parts
end

"""
    db_build_sql(; table = "items", select_parts = [], join_parts = [], where_parts = [])

Assemble an SQL SELECT statement from prepared parts.

# Arguments
- `table`: The name of the main table.
- `select_parts`: The columns to select, e.g. ["items.id", "articles.signature"].
- `join_parts`: The JOIN clauses, e.g. ["JOIN articles ON items.articles_id = articles.id"].
- `where_parts`: The conditions, combined with AND.

# Returns
- The SQL statement as string.
"""
function db_build_sql(; table = "items",
                      select_parts = String[],
                      join_parts = String[],
                      where_parts = String[])
    sql = "SELECT " * join(select_parts, ", ") * " FROM " * table
    if !isempty(join_parts)
        sql = sql * " " * join(join_parts, " ")
    end
    if !isempty(where_parts)
        sql = sql * " WHERE " * join(where_parts, " AND ")
    end
    return sql
end

"""
    db_table(con, table, cols = String[]; deleted = false,
             cond = Pair{String, Any}[],
             articles_cond = Pair{String, Any}[], articles_cols = String[],
             projects_cond = Pair{String, Any}[], projects_cols = String[])

Read a table from the database via a direct database connection.

The tables `"items"` and `"sections"`, can be 
joined to the articles via `<table>.articles_id = articles.id` and
to the projects via `articles.projects_id`.

# Arguments
- `con`: A database connection object (as returned by `db_connect`).
- `table`: The main table to read.
- `cols`: The columns to select from the main table. The ID column is always
  included.
- `deleted`: Deleted records are skipped by default. Set to true, to get all records.
- `cond`: The query conditions on the main table. Either a Dict or a vector
  of pairs `field => value`. The value is a plain value (operator `"="`), a
  vector of values (operator `in`) or a pair `"op" => value`, whose first
  element is used as the SQL operator (e.g. `"like"`). All conditions are
  combined with AND.
- `articles_cond`: The query conditions on the articles table. If not empty,
  the articles are joined via `<table>.articles_id = articles.id`.
- `articles_cols`: If not empty, the given article columns are added to the
  result (the articles are joined anyway).
- `projects_cond`: The query conditions on the projects table. If not empty,
  the projects are joined via `articles.projects_id = projects.id`
  (requires the articles join, which is added automatically).
- `projects_cols`: If not empty, the given project columns are added to the
  result (the projects are joined anyway).

# Returns
- A DataFrame with the query results.
"""
function db_table(con::MySQL.Connection, table::T, cols = String[];
                  deleted = false,
                  cond = Pair{String, Any}[],
                  articles_cond = Pair{String, Any}[],
                  articles_cols = String[],
                  projects_cond = Pair{String, Any}[],
                  projects_cols = String[]) where T<:AbstractString

    # Always return the ID column
    if !("id" in cols)
        push!(cols, "id")
    end
    
    # Normalize conditions to vectors of pairs field => value
    cond_entries = db_normalize_cond(cond)
    articles_cond_entries = db_normalize_cond(articles_cond)
    projects_cond_entries = db_normalize_cond(projects_cond)

    # Filter deleted rows
    if !deleted
        push!(cond_entries, "deleted" => "0")
    end

    # Build the SELECT clause
    join_projects = !isempty(projects_cols) || !isempty(projects_cond_entries)
    join_articles = !isempty(articles_cols) || !isempty(articles_cond_entries) || join_projects
    join_articles = join_articles && (table != "articles")

    select_parts = String[]
    push!(select_parts, join([table * "." * string(c) for c in cols], ", "))
    if !isempty(articles_cols)
        push!(select_parts, join(["articles." * string(c) for c in articles_cols], ", "))
    end
    if !isempty(projects_cols)
        push!(select_parts, join(["projects." * string(c) for c in projects_cols], ", "))
    end
    
    join_parts = String[]
    if join_articles
        push!(join_parts, "JOIN articles ON " * table * ".articles_id = articles.id")
    end
    if join_projects
        push!(join_parts, "JOIN projects ON articles.projects_id = projects.id")
    end

    # Build the WHERE clause using sql_cond
    where_parts = String[]
    append!(where_parts, db_condition_parts(cond_entries, table))
    if join_articles
        append!(where_parts, db_condition_parts(articles_cond_entries, "articles"))
    end
    if join_projects
        append!(where_parts, db_condition_parts(projects_cond_entries, "projects"))
    end

    sql = db_build_sql(;
        table = table,
        select_parts = select_parts,
        join_parts = join_parts,
        where_parts = where_parts)

    # @info sql

    df = DBInterface.execute(con, sql) |> DataFrame
    return df    
end
