open Lwt.Infix

let seconds_per_day = 86400.0

let snapshot_date () =
  let tm = Unix.gmtime (Unix.gettimeofday ()) in
  Printf.sprintf "%04d-%02d-%02d" (tm.tm_year + 1900) (tm.tm_mon + 1)
    tm.tm_mday

let capture_item ~snapshot_date ~item_id ~access_token =
  Db.has_portfolio_snapshot ~snapshot_date ~item_id >>= function
  | true -> Lwt.return_unit
  | false ->
    Plaid.get_accounts access_token >>= fun accounts ->
    Lwt.catch
      (fun () ->
        Plaid.get_investment_holdings access_token >|= fun holdings ->
        (holdings, None))
      (function
        | Plaid.Plaid_error { error_code; _ } as exn ->
          (match Plaid.classify_holdings_failure error_code with
           | Finished code -> Lwt.return (`Null, Some code)
           | Retry -> Lwt.fail exn)
        | exn -> Lwt.fail exn)
    >>= fun (holdings, investment_error) ->
    Db.save_portfolio_snapshot ~snapshot_date ~item_id
      ~accounts_json:(Yojson.Safe.to_string accounts)
      ~holdings_json:(Yojson.Safe.to_string holdings)
      ~investment_error
    >>= fun () ->
    (match investment_error with
     | Some error ->
       prerr_endline
         (Printf.sprintf "investment snapshot for %s incomplete: %s" item_id
            error)
     | None -> ());
    Lwt.return_unit

let capture_in_background ~item_id ~access_token =
  let snapshot_date = snapshot_date () in
  Lwt.async (fun () ->
    Lwt.catch
      (fun () -> capture_item ~snapshot_date ~item_id ~access_token)
      (fun exn ->
        prerr_endline
          (Printf.sprintf "portfolio snapshot for %s failed: %s" item_id
             (Printexc.to_string exn));
        Lwt.return_unit))

let sync_all () =
  let date = snapshot_date () in
  Db.get_active_tokens () >>= fun items ->
  Lwt_list.iter_s
    (fun (item_id, access_token, _created_at) ->
      Lwt.catch
        (fun () ->
          capture_item ~snapshot_date:date ~item_id ~access_token)
        (fun exn ->
          prerr_endline
            (Printf.sprintf "portfolio snapshot for %s failed: %s" item_id
               (Printexc.to_string exn));
          Lwt.return_unit))
    items

let seconds_until_next_day () =
  let now = Unix.gettimeofday () in
  let tm = Unix.gmtime now in
  let seconds_today =
    (tm.tm_hour * 60 * 60) + (tm.tm_min * 60) + tm.tm_sec
  in
  seconds_per_day -. float_of_int seconds_today

let start_daily_sync () =
  let rec run () =
    Lwt.catch sync_all (fun exn ->
      prerr_endline
        ("daily portfolio sync failed: " ^ Printexc.to_string exn);
      Lwt.return_unit)
    >>= fun () ->
    Lwt_unix.sleep (seconds_until_next_day ()) >>= run
  in
  Lwt.async run

let snapshots_json () =
  Db.get_portfolio_snapshots () >|= fun snapshots ->
  `List
    (List.map
       (fun (snapshot_date, item_id, accounts, holdings, investment_error) ->
         `Assoc
           [ ("snapshot_date", `String snapshot_date)
           ; ("item_id", `String item_id)
           ; ("accounts", Yojson.Safe.from_string accounts)
           ; ("holdings", Yojson.Safe.from_string holdings)
           ; ( "investment_error"
             , match investment_error with
               | Some error -> `String error
               | None -> `Null )
           ])
       snapshots)
