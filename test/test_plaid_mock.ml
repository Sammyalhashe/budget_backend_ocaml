open Lwt.Infix
open Budget_backend_lib

let check name predicate =
  if predicate then Printf.printf "%-36s PASS\n" name
  else failwith (name ^ " failed")

let string_field json name =
  Yojson.Safe.Util.(json |> member name |> to_string_option)

let list_field json name =
  Yojson.Safe.Util.(json |> member name |> to_list)

let () =
  Lwt_main.run
    (Plaid.create_link_token ~hosted_link:true () >>= fun link_json ->
     check "creates a Link token"
       (Option.is_some (string_field link_json "link_token"));
     Plaid.exchange_public_token "public-sandbox-test"
     >>= fun (exchange_json, item_id, access_token) ->
     check "exchanges a public token"
       (item_id <> "" && access_token <> ""
        && Option.is_some (string_field exchange_json "request_id"));
     Plaid.get_accounts access_token >>= fun accounts_json ->
     check "reads linked accounts" (list_field accounts_json "accounts" <> []);
     Plaid.get_transactions access_token "2026-05-01" "2026-05-31"
     >>= fun transactions_json ->
     check "reads transactions"
       (list_field transactions_json "transactions" <> []);
     Lwt.return_unit)
