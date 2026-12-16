#
# Functions for low level API access to Epigraf
#

"""
    api_setup(apiserver, apitoken = nothing; verbose = false)

Save API connection settings: use `apiserver` and `apitoken` or content of the settings file or prompt the user    

# Arguments
- `apiserver`: URL of the Epigraf server (including protocol)
- `apitoken`: Access token
- `verbose`: Show debug messages and URLs
"""
function api_setup(apiserver = nothing, apitoken = nothing; verbose::Union{Nothing, Bool} = nothing, settings_file = SETTINGS_FILE)
    settings_file_present = false
    if isfile(settings_file)        
        @info "Reading " settings_file        
        DotEnv.load!(ENV, settings_file; override=true)
        settings_file_present = true
    else
        @info "No settings file found"     
    end    

    # Ask user if keys are missing
    function store_user_response_in_env!(env_dict, key, arg, msg)
        if isnothing(arg)
            if (!haskey(env_dict, key))
                print("Please, " * msg * ": ")        
                env_dict[key] = readline()
            end 
        else
            env_dict[key] = arg
        end 
        return env_dict[key]
    end

    store_user_response_in_env!(ENV, "EPI_APISERVER", apiserver, "enter your server URL")
    store_user_response_in_env!(ENV, "EPI_APITOKEN", apitoken, "enter your access token")    
    
    if !isnothing(verbose)
        ENV["EPI_VERBOSE"] = verbose ? "true" : "false"
    else
        verbose = false
    end
    
    if (verbose) 
        @info "Using server" ENV["EPI_APISERVER"]        
    end
    return settings_file_present
    
end

"""
    api_clear_setup()

Clear entries in ENV
"""
function api_clear_setup()    
    if haskey(ENV, "EPI_APISERVER")
        delete!(ENV, "EPI_APISERVER")
    end
    if haskey(ENV, "EPI_APITOKEN")
        delete!(ENV, "EPI_APITOKEN")
    end
    return nothing
end

"""
    api_silent(silent = false)

Set silent mode

In silent mode, all user prompts are automatically confirmed.
Be careful, this will skip the prompt to confirm operations
on the live server.

# Arguments
- `silent`: Boolean
"""
function api_silent(silent = false)
    ENV["EPI_SILENT"] = silent
end

"""
    api_buildurl(endpoint, query = Dict{String, String}(), database = nothing, extension = "json")

Build base URL

# Arguments
- `endpoint`: The endpoint, e.g. articles/import
- `query`: Query parameters for the endpoint
- `database`: The database name
- `extension`: Extension added to the URL path, defaults to json.
"""
function api_buildurl(endpoint, query = Dict{String, String}(), database = nothing, extension = "json"; silent::Union{Nothing, Bool} = nothing)

    server = get(ENV, "EPI_APISERVER", "")
    token = get(ENV, "EPI_APITOKEN", "")
    verbose = get(ENV, "EPI_VERBOSE", "false") === "true"
    silent = isnothing(silent) ? get(ENV, "EPI_SILENT", "false") === "true" : silent    

    uri_query = Dict("token" => token)

    if !startswith(endpoint, "/")
        endpoint = "/" * endpoint
    end

    # merge query params in endpoint
    parsed_endpoint = URI(endpoint)
    merge!(uri_query, query, URIs.queryparams(parsed_endpoint))

    # add extension
    endpoint = parsed_endpoint.path
    endpoint_extension = splitext(endpoint)[2]
    if endpoint_extension != "" # endpoint extension is already there and takes precedence
        extension = "" 
    elseif isnothing(extension)
        extension = ""
    elseif !isnothing(extension) && !startswith(extension, ".")
        extension = "." * extension
    end

    if !isnothing(database)
        uri_path = "/epi/" * database * endpoint * extension
    else
        uri_path = endpoint * extension
    end

    uri = URI(
        scheme = URI(server).scheme,
        host = URI(server).host,
        path = uri_path,
        query = uri_query
    )    

    if verbose && !silent
        uri_display_query = copy(query)
        uri_display_query["token"] = "XxX"
        uri_display = URI(
            scheme = URI(server).scheme,
            host = URI(server).host,
            path = uri_path,
            query = uri_display_query
        )
        @info string(uri_display)
    end

    return string(uri)
end

"""
    api_job_create(endpoint, params, database, payload = nothing)

Create and execute a job

# Arguments
- `endpoint`: The endpoint supporting job creation
- `params`: Query parameters
- `database`: The selected database
- `payload`: The data posted to the job endpoint
- `silent`: Whether to suppress status messages and confirmation prompts.
  Set to `true` or `false` to override the `EPI_SILENT` environment variable;
  leave `nothing` (default) to use it.
"""
function api_job_create(endpoint, params, database, payload = nothing; silent::Union{Nothing, Bool} = nothing)
    
    server = get(ENV, "EPI_APISERVER", "")
    if isnothing(silent)
        silent = get(ENV, "EPI_SILENT", "false") === "true"
    end

    if isempty(server)
        error("Server is not set. Check call for api_setup")
    end

    if !silent
        println("Creating job on server " * server)
    end

    if !silent && !is_local_server(server)
        confirm_action()
    end

    url = api_buildurl(endpoint, params, database)



    headers = Dict("Content-Type" => "application/json")
    payload_json = JSON.json(payload)
    
    resp = HTTP.post(url, headers, payload_json)
    
    body = JSON.parse(String(resp.body))
    job_id = get(body, "job_id", nothing)

    error_flag = false
    message = nothing

    if resp.status != 200
        error_flag = true
        message = get(get(body, "error", Dict()), "message", nothing)
    elseif get(body, "success", true) != true
        error_flag = true
        message = get(body, "message", nothing)
    elseif isnothing(job_id)
        error_flag = true
        message = "No job ID found."
    end

    if error_flag
        throw(ErrorException("Could not create job: " * string(message)))
    end

    if !isnothing(message)
        println(message)
    end

    api_job_execute(job_id)
end

"""
    api_job_execute(job_id)

Execute a job

# Arguments
- `job_id`: The job ID
"""
function api_job_execute(job_id)    
    println("Starting job " * string(job_id) * ".")

    url = api_buildurl("jobs/execute/" * string(job_id))

    result = []
    polling = true
    error_flag = false
    message = ""
    solved = DataFrame()
    downloads = DataFrame()
    while polling
        
        resp = HTTP.post(url)    

        body = JSON.parse(String(resp.body))
        newresult = nothing

        if resp.status != 200
            polling = false
            error_flag = true
            message = get(get(body, "error", Dict()), "message", nothing)
        elseif get(get(body, "job", Dict()), "error", false) != false
            polling = false 
            error_flag = true
            message = get(get(body, "job", Dict()), "error", nothing)
        elseif !isnothing(get(get(body, "job", Dict()), "nextUrl", nothing))
            polling = true
            error_flag = false
            message = get(get(body, "job", Dict()), "message", nothing)
            newresult = get(get(body, "job", Dict()),"result", nothing)

            delay = get(get(body, "job", Dict()), "delay", 0)
            if delay > 0
                sleep(1)
            end

            progressCurrent = get(get(body, "job", Dict()), "progress", nothing)
            progressMax = get(get(body, "job", Dict()), "progressmax", -1)
            if progressMax == -1
                println("Progress " * string(progressCurrent))
            else
                println("Progress " * string(progressCurrent) * " / " * string(progressMax))
            end
        else
            polling = false
            error_flag = false
            message = get(body, "message", nothing)
            newresult = get(get(body, "job", Dict()), "result", nothing)
        end

        if !isnothing(newresult)
            push!(result, newresult)
        end

        if !isnothing(message)
            println(message)
        end
    end

    solved = []
    if length(result) > 0
        solved = vcat([DataFrame(x["solved"]) for x in result]...)
        result = [delete!(x, "solved") for x in result]
    end

    downloads = []
    if length(result) > 0
        downloads = vcat([DataFrame(x["downloads"]) for x in result]...)
        result = [delete!(x, "downloads") for x in result]
    end

    return (polling = polling, error = error_flag, message = message, data = result, solved = solved, downloads = downloads)
end

"""
    api_table(db, endpoint, params = Dict{String, String}(), maxpages = 1, silent = nothing)

Download tables

Fetches tables such as articles, projects or properties

# Arguments
- `endpoint`: The endpoint path (e.g. "articles/index" or "articles/view/1")
- `params`: A named list of query params. Can be a Dict, a NamedTuple or a
  vector of pairs; keys and values are converted to strings. The passed
  params are not modified.
- `db`: The database name
- `maxpages`: Maximum number of pages to request. Set to 1 for non-paginated tables.
- `silent`: Whether to suppress status messages. Set to `true` or `false` to override
  the `EPI_SILENT` environment variable; leave `nothing` (default) to use it.
"""
function api_table(db, endpoint, params = Dict{String, String}(); maxpages = 1, silent::Union{Nothing, Bool} = nothing)

    # Fall back to the environment if no silent parameter is given
    if isnothing(silent)
        silent = get(ENV, "EPI_SILENT", "false") === "true"
    end

    # Normalize params into a fresh Dict (does not mutate the caller's params)
    if params isa AbstractDict
        params = Dict{String, String}(string(k) => string(v) for (k, v) in params)
    elseif params isa NamedTuple
        params = Dict{String, String}(string(k) => string(v) for (k, v) in pairs(params))
    elseif params isa AbstractVector
        params = Dict{String, String}(string(p.first) => string(p.second) for p in params)
    else
        throw(ArgumentError("params must be a Dict, a NamedTuple or a vector of pairs"))
    end

    data = DataFrame()
    rows = DataFrame()
    page = 1


    fetchmore = true
    while fetchmore
        params["page"] = string(page)
        url = api_buildurl(endpoint, params, db, "csv", silent=silent)        

        if !silent
            if maxpages == 1
                println("Fetching data from " * endpoint * ".")
            else
                println("Fetching page " * string(page) * " from " * endpoint * ".")
            end
            csv_maxwarnings = 1000;
        else
            csv_maxwarnings = 7;
        end
        message = nothing        
        rows = DataFrame()
        try
            resp = HTTP.get(url)            

            if resp.status == 200
                body = String(resp.body)
                rows = CSV.read(IOBuffer(body), delim = ';', DataFrame; maxwarnings=csv_maxwarnings)            
            else                
                message = "Error " * string(resp.status) * ": " * String(resp.body)
            end
        catch e
            if e.status == 404
                message = "No more data found."                
            else
                message = string(e)
            end            
        end

        if !isnothing(message)
            println(message)
        end

        if nrow(rows) > 0
            if isempty(data)
                data = similar(rows, 0)
            end
            cols = intersect(names(data), names(rows))
            data = vcat(data[:, cols], rows[:, cols])
            fetchmore = (page < maxpages)
            page += 1
        else
            fetchmore = false
        end
    end

    if !silent
        println("Fetched " * string(nrow(data)) * " records from " * endpoint * ".")
    end

    if nrow(data) > 0
        for col in names(data)
            if eltype(data[!, col]) == String
                try
                    data[!, col] = parse.(eltype(data[!, col]), data[!, col])
                catch
                end
            end
        end
    end

    return to_epitable(data, Dict("endpoint" => endpoint, "params" => params, "db" => db))
end

"""
    api_post(endpoint, params = Dict(), payload = nothing, database = nothing)

Post data to epigraf

# Arguments
- `endpoint`: The endpoint path
- `params`: Query parameters
- `payload`: The data posted to the endpoint
- `database`: The selected database
"""
function api_post(endpoint, params = Dict(), payload = nothing, database = nothing)
    result = api_request(endpoint, params, payload, database, HTTP.post)
    return result
end

"""
    api_upload(endpoint, params = Dict(), filepath = nothing, mimetype = nothing, overwrite = false, database = nothing)

Upload file to epigraf

# Arguments
- `endpoint`: The endpoint path
- `params`: Query parameters
- `filepath`: A full path to the local file
- `mimetype`: The mime type of the file. Will be guessed if empty.
- `overwrite`: Whether to overwrite existing files.
- `database`: The selected database
"""
function api_upload(endpoint, params = Dict(), filepath = nothing, mimetype = nothing, overwrite = false, database = nothing)
    payload = Dict("FileData[0]" => filepath, "FileOverwrite" => overwrite ? "1" : "0")
    result = api_request(endpoint, params, payload, database, HTTP.post, "multipart")
    return result
end

"""
    api_download(endpoint, params = Dict(), filename = nothing, filepath = nothing, overwrite = false, database = nothing)

Download a file from Epigraf

# Arguments
- `endpoint`: The endpoint path.
- `params`: Query parameters.
- `filename`: A file name or a full path to the local file.
- `filepath`: A target folder path
- `overwrite`: Whether to overwrite existing files.
- `database`: The selected database.
"""
function api_download(endpoint, params = Dict(), filename = nothing, filepath = nothing, overwrite = false, database = nothing)    
    server = get(ENV, "EPI_APISERVER", "")

    silent = get(ENV, "EPI_SILENT", false) === "true"
    if !silent
        println("Downloading file from " * server)
    end

    destfile = isnothing(filepath) ? filename : joinpath(filepath, filename)

    url = api_buildurl(endpoint, params, database, nothing)

    resp = HTTP.get(url)
    
    error_flag = false
    message = nothing

    if resp.status != 200
        error_flag = true
        body = JSON.parse(String(resp.body))
        message = get(get(body, "error", Dict()), "message", nothing)
    end

    if !isnothing(message)
        println(message)
    else
        println("Downloaded file to " * destfile)
    end

    return (error = error_flag, data = destfile)
end

"""
    api_delete(endpoint, params = Dict(), payload = nothing, database = nothing)

Delete epigraf data

# Arguments
- `endpoint`: The endpoint path
- `params`: Query parameters
- `payload`: The data posted to the endpoint
- `database`: The selected database
"""
function api_delete(endpoint, params = Dict(), payload = nothing, database = nothing)
    result = api_request(endpoint, params, payload, database, HTTP.delete)
    return result
end

"""
    api_patch(data, db, table = nothing, type = nothing, wide = true, silent = nothing)

Patch data

Update records in the database using the API.
Existing records will be updated, missing records will be created.
The function supports uploading all data related to articles:
articles, sections, items, links, footnotes, properties, projects, users, types.
The IRI path in the ID column of the dataframe must contain the specific table name.

# Arguments
- `data`: A dataframe with the column `id`.
         Additional columns such as norm_data will be written to the record.
         The id must either be a a valid IRI path (e.g. properties/objecttypes/xxx)
         or an id prefixed by the table name (e.g. properties-12).
         Patching properties with prefixed ids requires a `type` column
         that contains the property type.
         Column names with table names as prefixes will be extracted, if wide is set to TRUE (default).
- `db`: The database name
- `table`: Optional: Check that the data only contains rows for a specific table
- `type`: Optional: Check that the data only contains rows with a specific type
- `wide`: Convert wide format to long format.
         If TRUE, column names prefixed with "properties", "items", "sections", "articles"
         and "projects" followed by a dot (e.g. "properties.id",
        "properties.lemma") will be extracted and patched as additional records.
- `silent`: Whether to suppress status messages and confirmation prompts.
         Set to `true` or `false` to override the `EPI_SILENT` environment variable;
         leave `nothing` (default) to use it.
"""
function api_patch(data, db; table = nothing, type = nothing, wide = true, silent::Union{Nothing, Bool} = nothing)
    if isnothing(silent)
        silent = get(ENV, "EPI_SILENT", "false") === "true"
    end

    if wide
        data = epi_wide_to_long(data)
    end

    # Validate IDs: every row needs a valid IRI path or table-prefixed ID
    ids_valid = all(map(id -> epi_is_iripath(id; table = table, type = type) || epi_is_id(id, table), data.id))
    if !ids_valid
        throw(ErrorException("Data is empty or contains NA values."))
    end

    # Reorder: id column first
    select!(data, :id, Not(:id))    

    # Remove completely empty columns (keeps the id column)
    data = drop_empty_columns(data)

    # Remove rows where all values are missing
    data = filter(row -> any(!ismissing, row), data)

    if (nrow(data) == 0) || (ncol(data) == 0)
        throw(ErrorException("Data is empty or contains NA values."))
    end

    if (ncol(data) == 1) && (names(data) == ["id"])
        throw(ErrorException("Skipped, the data only contains the ID column."))
    end

    if !silent
        println("Uploading " * string(nrow(data)) * " rows.")
    end

    # Convert the dataframe into an array of row objects for the JSON payload
    # (JSON.jl writes a dataframe column-oriented, but the import task
    # expects an array of row objects, as jsonlite does in R)
    data_rows = [Dict(string(k) => (ismissing(v) ? nothing : v) for (k, v) in pairs(row))
                 for row in eachrow(data)]

    # @info data
    params = Dict{String, String}()
    api_job_create("articles/import", params, db, Dict("data" => data_rows); silent = silent)
end

"""
    api_request(endpoint, params = Dict(), payload = nothing, database = nothing, method = HTTP.post, encode = "json", silent = nothing)

Send request to epigraf

# Arguments
- `endpoint`: The endpoint supporting job creation
- `params`: Query parameters
- `payload`: The data posted to the endpoint
- `database`: The selected database
- `method`: One of the HTTP functions (HTTP.post, HTTP.delete)
- `encode`: Payload encoding. Passed to the HTTP method function.
- `silent`: Whether to suppress status messages and confirmation prompts.
  Set to `true` or `false` to override the `EPI_SILENT` environment variable;
  leave `nothing` (default) to use it.
"""
function api_request(endpoint, params = Dict(), payload = nothing, database = nothing, method = HTTP.post, encode = "json"; silent::Union{Nothing, Bool} = nothing)
    
    server = get(ENV, "EPI_APISERVER", "")

    if isnothing(silent)
        silent = get(ENV, "EPI_SILENT", "false") === "true"
    end
    if !silent
        println("Posting data to " * server)
    end

    if !silent && !is_local_server(server)
        confirm_action()
    end

    url = api_buildurl(endpoint, params, database)

    headers = Dict("Content-Type" => "application/json")

    resp = method(url, headers, JSON.json(payload))
    

    body = JSON.parse(String(resp.body))

    error_flag = false
    message = nothing

    if resp.status != 200
        error_flag = true
        message = get(get(body, "error", Dict()), "message", nothing)
    elseif get(get(body, "status", Dict()), "success", true) != true
        error_flag = true
        message = get(get(body, "status", Dict()), "message", nothing)
    end

    if !isnothing(message)
        println(message)
    end

    return (error = error_flag, data = body)
end

"""
    to_epitable(data, source = nothing)

Add the epi_tbl class and make it remember its source

# Arguments
- `data`: A tibble
- `source`: A named vector of source parameters, containing endpoint, parameters and database name
"""
function to_epitable(data, source = nothing)
        
    # source can be stored as an attribute to data (not implemented)
    
    id_cols = intersect(["database", "table", "row", "type", "norm_iri"], names(data))
    belongsto_id_cols = [col for col in names(data) if endswith(col, "id")]
    belongsto_name_cols = intersect(["project", "article", "section", "item", "property", "footnote"], names(data))
    state_cols = [col for col in names(data) if startswith(col, "created") || startswith(col, "modified")]
    content_cols = setdiff(names(data), vcat(id_cols, belongsto_id_cols, belongsto_name_cols, state_cols))

    data = select(data, vcat(id_cols, content_cols, belongsto_name_cols, belongsto_id_cols, state_cols))
    
    return data
end

