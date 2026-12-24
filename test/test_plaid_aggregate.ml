(* Pure checks for the bank-beside-brokerage Plaid behavior. No HTTP. *)

open Budget_backend_lib

let failures = ref 0

let check name ~expected ~actual =
  let ok = expected = actual in
  if not ok then incr failures;
  Printf.printf "%-52s %s\n" name (if ok then "PASS" else "FAIL");
  if not ok then Printf.printf "    expected %s, got %s\n" expected actual

let strings = function
  | `List values ->
    List.map (function `String value -> value | _ -> "?") values
  | _ -> []

let field json name =
  match json with
  | `Assoc fields ->
    (match List.assoc_opt name fields with Some value -> value | None -> `Null)
  | _ -> `Null

let list_len json name =
  match field json name with `List rows -> List.length rows | _ -> -1

let () =
  let token_fields = Plaid.link_token_fields () in
  let products = strings (field (`Assoc token_fields) "products") in
  let required =
    strings (field (`Assoc token_fields) "required_if_supported_products")
  in
  check "link token requires transactions" ~expected:"transactions"
    ~actual:(String.concat "," products);
  check "investments required when supported" ~expected:"investments"
    ~actual:(String.concat "," required);
  let overlap =
    List.exists (fun product -> List.mem product required) products
  in
  check "product lists do not overlap" ~expected:"false"
    ~actual:(string_of_bool overlap);

  let day code =
    match Plaid.classify_holdings_failure code with
    | Plaid.Finished stored -> stored
    | Plaid.Retry -> "retry"
  in
  check "unsupported investments finishes the day"
    ~expected:"PRODUCT_NOT_ENABLED" ~actual:(day "PRODUCT_NOT_ENABLED");
  check "invalid product finishes the day" ~expected:"INVALID_PRODUCT"
    ~actual:(day "INVALID_PRODUCT");
  check "no investment accounts finishes the day"
    ~expected:"NO_INVESTMENT_ACCOUNTS"
    ~actual:(day "NO_INVESTMENT_ACCOUNTS");
  check "product not ready stays open" ~expected:"retry"
    ~actual:(day "PRODUCT_NOT_READY");
  check "login required stays open" ~expected:"retry"
    ~actual:(day "ITEM_LOGIN_REQUIRED");

  let account name = `Assoc [ ("account_id", `String name) ] in
  let security name = `Assoc [ ("security_id", `String name) ] in
  let holding name = `Assoc [ ("holding", `String name) ] in
  let txn name = `Assoc [ ("investment_transaction_id", `String name) ] in
  (match
     Plaid_aggregate.combine
       ~fields:[ "accounts"; "holdings"; "securities" ]
       ~expected:[]
       [ Plaid_aggregate.Ok
           (`Assoc
              [ ("accounts", `List [ account "bank" ])
              ; ("holdings", `List [ holding "h1" ])
              ; ("securities", `List [ security "s1" ])
              ])
       ; Plaid_aggregate.Ok
           (`Assoc
              [ ("accounts", `List [ account "broker" ])
              ; ("holdings", `List [ holding "h2" ])
              ; ("securities", `List [ security "s2" ])
              ])
       ]
   with
  | Plaid_aggregate.Success json ->
    check "holdings merge keeps both accounts" ~expected:"2"
      ~actual:(string_of_int (list_len json "accounts"));
    check "holdings merge keeps both securities" ~expected:"2"
      ~actual:(string_of_int (list_len json "securities"))
  | Plaid_aggregate.Failure _ ->
    check "holdings merge keeps both accounts" ~expected:"success"
      ~actual:"failure");

  (match
     Plaid_aggregate.combine
       ~fields:[ "investment_transactions"; "securities"; "accounts" ]
       ~expected:[]
       [ Plaid_aggregate.Ok
           (`Assoc
              [ ("investment_transactions", `List [ txn "t1" ])
              ; ("securities", `List [ security "s1" ])
              ; ("accounts", `List [ account "broker" ])
              ])
       ; Plaid_aggregate.Ok
           (`Assoc
              [ ("investment_transactions", `List [ txn "t2" ])
              ; ("securities", `List [ security "s2" ])
              ; ("accounts", `List [ account "broker-2" ])
              ])
       ]
   with
  | Plaid_aggregate.Success json ->
    check "investment transactions merge both rows" ~expected:"2"
      ~actual:(string_of_int (list_len json "investment_transactions"));
    check "investment transactions keep both securities" ~expected:"2"
      ~actual:(string_of_int (list_len json "securities"))
  | Plaid_aggregate.Failure _ ->
    check "investment transactions merge both rows" ~expected:"success"
      ~actual:"failure");

  let err code =
    Plaid_aggregate.Error
      {
        item_id = "item-bank";
        error_code = code;
        error_message = "from plaid";
      }
  in
  let investment_expected =
    [ "PRODUCT_NOT_ENABLED"; "INVALID_PRODUCT"; "NO_INVESTMENT_ACCOUNTS" ]
  in
  (match
     Plaid_aggregate.combine ~fields:[ "accounts" ] ~expected:[]
       [ Plaid_aggregate.Ok (`Assoc [ ("accounts", `List [ account "broker" ]) ])
       ; err "ITEM_LOGIN_REQUIRED"
       ]
   with
  | Plaid_aggregate.Success json ->
    check "one item error keeps the other accounts" ~expected:"1"
      ~actual:(string_of_int (list_len json "accounts"));
    check "partial success records the item error" ~expected:"1"
      ~actual:(string_of_int (list_len json "item_errors"))
  | Plaid_aggregate.Failure _ ->
    check "one item error keeps the other accounts" ~expected:"success"
      ~actual:"failure");

  (match
     Plaid_aggregate.combine ~fields:[ "accounts" ] ~expected:[]
       [ err "API_ERROR"; err "ITEM_LOGIN_REQUIRED" ]
   with
  | Plaid_aggregate.Failure _ ->
    check "every account fetch failing is a failure" ~expected:"failure"
      ~actual:"failure"
  | Plaid_aggregate.Success _ ->
    check "every account fetch failing is a failure" ~expected:"failure"
      ~actual:"success");

  (match
     Plaid_aggregate.combine
       ~fields:[ "accounts"; "holdings"; "securities" ]
       ~expected:investment_expected
       [ err "PRODUCT_NOT_ENABLED" ]
   with
  | Plaid_aggregate.Success json ->
    check "a bank-only book still returns holdings" ~expected:"0"
      ~actual:(string_of_int (list_len json "holdings"))
  | Plaid_aggregate.Failure _ ->
    check "a bank-only book still returns holdings" ~expected:"success"
      ~actual:"failure");

  (match
     Plaid_aggregate.combine
       ~fields:[ "accounts"; "holdings"; "securities" ]
       ~expected:investment_expected
       [ err "PRODUCT_NOT_READY" ]
   with
  | Plaid_aggregate.Failure _ ->
    check "holdings not ready fails the route" ~expected:"failure"
      ~actual:"failure"
  | Plaid_aggregate.Success _ ->
    check "holdings not ready fails the route" ~expected:"failure"
      ~actual:"success");

  let n_rows n = List.init n (fun i -> `Int i) in
  let page rows total = { Plaid.rows; extras = []; total } in
  let rows, _extras =
    Plaid.walk_pages ~page_size:500 ~max_pages:20 (fun offset ->
      if offset = 0 then page (n_rows 500) (Some 620)
      else page (n_rows 120) (Some 620))
  in
  check "two pages become 620 rows" ~expected:"620"
    ~actual:(string_of_int (List.length rows));
  check "page walk keeps the first row" ~expected:"0"
    ~actual:(match rows with `Int n :: _ -> string_of_int n | _ -> "empty");
  check "page walk keeps the second page" ~expected:"0"
    ~actual:
      (match List.nth rows 500 with `Int n -> string_of_int n | _ -> "missing");

  let short, _ =
    Plaid.walk_pages ~page_size:500 ~max_pages:20 (fun _offset ->
      page (n_rows 10) None)
  in
  check "a short page ends the walk" ~expected:"10"
    ~actual:(string_of_int (List.length short));

  let calls = ref 0 in
  let full, _ =
    Plaid.walk_pages ~page_size:500 ~max_pages:20 (fun _offset ->
      incr calls;
      page (n_rows 500) None)
  in
  check "a missing total stops at 20 pages" ~expected:"20"
    ~actual:(string_of_int !calls);
  check "twenty full pages hold 10000 rows" ~expected:"10000"
    ~actual:(string_of_int (List.length full));

  if !failures > 0 then exit 1
