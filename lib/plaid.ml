(* Plaid API integration (sandbox, dummy credentials) *)

open Lwt.Infix
open Yojson.Safe

let client_id = Sys.getenv_opt "PLAID_CLIENT_ID" |> Option.value ~default:"dummy_client_id"
let secret = Sys.getenv_opt "PLAID_SECRET" |> Option.value ~default:"dummy_secret"
let env = Sys.getenv_opt "PLAID_ENV" |> Option.value ~default:"sandbox"
(* PLAID_BASE_URL overrides the environment-derived host, so the client can be
   pointed at a local stub in tests. *)
let base_url =
  match Sys.getenv_opt "PLAID_BASE_URL" with
  | Some url -> url
  | None ->
    match env with
    | "production" -> "https://production.plaid.com"
    | "development" -> "https://development.plaid.com"
    | _ -> "https://sandbox.plaid.com"
let webhook_url = Sys.getenv_opt "PLAID_WEBHOOK_URL"

let default_headers =
  let h = Cohttp.Header.init () in
  let h = Cohttp.Header.add h "Content-Type" "application/json" in
  let h = Cohttp.Header.add h "PLAID-CLIENT-ID" client_id in
  Cohttp.Header.add h "PLAID-SECRET" secret

(* Plaid answers failures with a well-formed JSON error object and a 4xx/5xx
   status. Parsed as success it yields empty strings for every field, which is
   indistinguishable from a real response, so all calls funnel through
   post_json and raise instead. *)
exception Plaid_error of { status : int; error_code : string; error_message : string }

let () =
  Printexc.register_printer (function
    | Plaid_error { status; error_code; error_message } ->
      Some (Printf.sprintf "Plaid API error (HTTP %d) %s: %s"
              status error_code error_message)
    | _ -> None)

let credentials =
  [ ("client_id", `String client_id); ("secret", `String secret) ]

let post_json path fields =
  let uri = Uri.of_string (base_url ^ path) in
  let body = Cohttp_lwt.Body.of_string (to_string (`Assoc (credentials @ fields))) in
  Cohttp_lwt_unix.Client.post ~headers:default_headers ~body uri
  >>= fun (resp, body) ->
  let status = Cohttp.Code.code_of_status (Cohttp.Response.status resp) in
  Cohttp_lwt.Body.to_string body >>= fun body_str ->
  let json = try from_string body_str with _ -> `Null in
  if status >= 200 && status < 300 then Lwt.return json
  else
    let field key =
      match json with
      | `Assoc fields ->
        (match List.assoc_opt key fields with Some (`String s) -> s | _ -> "")
      | _ -> ""
    in
    Lwt.fail
      (Plaid_error
         { status
         ; error_code = field "error_code"
         ; error_message = field "error_message"
         })

(* Transactions stay required, so a bank can be linked. Investments are
   required only where the institution and the selected account support them. *)
let link_token_fields () =
  [ ("client_name", `String "Budget Backend")
  ; ("language", `String "en")
  ; ("country_codes", `List [ `String "US" ])
  ; ("products", `List [ `String "transactions" ])
  ; ("required_if_supported_products", `List [ `String "investments" ])
  ; ("user", `Assoc [ ("client_user_id", `String "user-1") ])
  ]

let create_link_token ?(hosted_link = false) ?webhook () =
  let fields =
    match webhook with
    | Some url -> ("webhook", `String url) :: link_token_fields ()
    | None -> link_token_fields ()
  in
  let fields =
    if hosted_link then ("hosted_link", `Assoc []) :: fields else fields
  in
  post_json "/link/token/create" fields

let exchange_public_token public_token =
  post_json "/item/public_token/exchange"
    [ ("public_token", `String public_token) ]
  >|= fun json ->
  let fields = match json with
    | `Assoc fields -> fields
    | _ -> []
  in
  let item_id = match List.assoc_opt "item_id" fields with
    | Some (`String id) -> id
    | _ -> ""
  in
  let access_token = match List.assoc_opt "access_token" fields with
    | Some (`String token) -> token
    | _ -> ""
  in
  (json, item_id, access_token)

(* A stored portfolio row means holdings will not be retried today. These
   codes are stable for a bank item: the product was not on the item, or the
   item has no investment accounts. Anything else, including PRODUCT_NOT_READY,
   leaves the day open. *)
type holdings_failure =
  | Finished of string
  | Retry

let classify_holdings_failure error_code =
  match error_code with
  | "PRODUCT_NOT_ENABLED" | "INVALID_PRODUCT" | "NO_INVESTMENT_ACCOUNTS" ->
    Finished error_code
  | _ -> Retry

let transactions_page_size = 500

let transactions_max_pages = 20

type page_batch = {
  rows : Yojson.Safe.t list;
  extras : Yojson.Safe.t list list;
  total : int option;
}

let page_done ~page_size ~fetched ~count ~total =
  count < page_size
  || match total with Some total -> fetched >= total | None -> false

let extend_pages (rows, extras) batch =
  let rows = rows @ batch.rows in
  let extras =
    match extras with
    | [] -> batch.extras
    | prev -> List.map2 (fun a b -> a @ b) prev batch.extras
  in
  (rows, extras)

let walk_pages ~page_size ~max_pages fetch =
  let rec loop offset page_no acc =
    if page_no >= max_pages then acc
    else
      let batch = fetch offset in
      let acc = extend_pages acc batch in
      let count = List.length batch.rows in
      let fetched = List.length (fst acc) in
      if page_done ~page_size ~fetched ~count ~total:batch.total then acc
      else loop (offset + count) (page_no + 1) acc
  in
  loop 0 0 ([], [])

let list_field json name =
  match Yojson.Safe.Util.member name json with `List xs -> xs | _ -> []

let total_field json name =
  match Yojson.Safe.Util.member name json with
  | `Int i -> Some i
  | `Intlit s -> int_of_string_opt s
  | _ -> None

let batch_of_json ~rows_field ~total_name ~extra_fields json =
  {
    rows = list_field json rows_field;
    extras = List.map (fun name -> list_field json name) extra_fields;
    total = total_field json total_name;
  }

let collect_pages ~rows_field ~total_name ~extra_fields fetch =
  let rec loop offset page_no acc =
    if page_no >= transactions_max_pages then Lwt.return acc
    else
      fetch offset >>= fun json ->
      let batch =
        batch_of_json ~rows_field ~total_name ~extra_fields json
      in
      let acc = extend_pages acc batch in
      let count = List.length batch.rows in
      let fetched = List.length (fst acc) in
      if
        page_done ~page_size:transactions_page_size ~fetched ~count
          ~total:batch.total
      then Lwt.return acc
      else loop (offset + count) (page_no + 1) acc
  in
  loop 0 0 ([], [])

let page_options offset =
  `Assoc
    [ ("count", `Int transactions_page_size); ("offset", `Int offset) ]

let get_transactions access_token start_date end_date =
  collect_pages ~rows_field:"transactions" ~total_name:"total_transactions"
    ~extra_fields:[]
    (fun offset ->
      post_json "/transactions/get"
        [ ("access_token", `String access_token)
        ; ("start_date", `String start_date)
        ; ("end_date", `String end_date)
        ; ("options", page_options offset)
        ])
  >|= fun (rows, _extras) -> `Assoc [ ("transactions", `List rows) ]

let get_investment_holdings access_token =
  post_json "/investments/holdings/get" [ ("access_token", `String access_token) ]

let get_investment_transactions access_token start_date end_date =
  collect_pages ~rows_field:"investment_transactions"
    ~total_name:"total_investment_transactions"
    ~extra_fields:[ "securities"; "accounts" ]
    (fun offset ->
      post_json "/investments/transactions/get"
        [ ("access_token", `String access_token)
        ; ("start_date", `String start_date)
        ; ("end_date", `String end_date)
        ; ("options", page_options offset)
        ])
  >|= fun (rows, extras) ->
  let securities, accounts =
    match extras with [ securities; accounts ] -> (securities, accounts) | _ -> ([], [])
  in
  `Assoc
    [ ("investment_transactions", `List rows)
    ; ("securities", `List securities)
    ; ("accounts", `List accounts)
    ]

let get_link_token_results link_token =
  post_json "/link/token/get" [ ("link_token", `String link_token) ]

let get_webhook_verification_key ?key_id () =
  let fields =
    match key_id with
    | Some id -> [ ("key_id", `String id) ]
    | None -> []
  in
  post_json "/webhook_verification_key/get" fields

let get_accounts access_token =
  post_json "/accounts/get" [ ("access_token", `String access_token) ]
