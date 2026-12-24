(* Per-item Plaid payloads merged into one response. A [Plaid_error] stays
   with its item. An unexpected exception is left to the caller. *)

type item_error = {
  item_id : string;
  error_code : string;
  error_message : string;
}

type item_result =
  | Ok of Yojson.Safe.t
  | Error of item_error

type outcome =
  | Success of Yojson.Safe.t
  | Failure of Yojson.Safe.t

let list_field json name =
  match Yojson.Safe.Util.member name json with `List xs -> xs | _ -> []

let merge_fields fields results =
  let payloads =
    List.filter_map (function Ok json -> Some json | Error _ -> None) results
  in
  List.map
    (fun field ->
      ( field
      , `List (List.concat_map (fun json -> list_field json field) payloads)
      ))
    fields

let error_json error =
  `Assoc
    [ ("item_id", `String error.item_id)
    ; ("error_code", `String error.error_code)
    ; ("error_message", `String error.error_message)
    ]

let item_errors results =
  List.filter_map
    (function Error error -> Some (error_json error) | Ok _ -> None)
    results

(* [expected] codes are normal for a route, such as a bank item asked for
   holdings. They are reported and do not by themselves fail the response.
   The response fails when nothing succeeded and some error is outside that
   set. *)
let combine ~fields ~expected results =
  let errors = item_errors results in
  let body =
    `Assoc
      (merge_fields fields results
      @ match errors with [] -> [] | errors -> [ ("item_errors", `List errors) ]
      )
  in
  let any_ok =
    List.exists (function Ok _ -> true | Error _ -> false) results
  in
  let hard_failure =
    List.exists
      (function
        | Error error -> not (List.mem error.error_code expected)
        | Ok _ -> false)
      results
  in
  if any_ok || not hard_failure then Success body else Failure body
