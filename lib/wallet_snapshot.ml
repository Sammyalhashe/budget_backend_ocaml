(* Daily crypto balances from the wallet-watcher library.

   WALLET_CONFIG points at a wallet-watcher config.json. When it is unset,
   crypto sync stays off and Plaid snapshots are unaffected. A complete UTC
   day is kept; a partial fetch is replaced on the next run. Adding an
   address rewrites that file and drops today's row so the next sync fetches
   the new wallet. *)

open Lwt.Infix

let seconds_per_day = 86400.0

let snapshot_date () =
  let tm = Unix.gmtime (Unix.gettimeofday ()) in
  Printf.sprintf "%04d-%02d-%02d" (tm.tm_year + 1900) (tm.tm_mon + 1) tm.tm_mday

let seconds_until_next_day () =
  let tm = Unix.gmtime (Unix.gettimeofday ()) in
  let seconds_today = (tm.tm_hour * 60 * 60) + (tm.tm_min * 60) + tm.tm_sec in
  seconds_per_day -. float_of_int seconds_today

let json_string_option = function Some value -> `String value | None -> `Null

let json_float_option = function Some value -> `Float value | None -> `Null

let balances_json (portfolio : Wallet_watcher.Portfolio.t) =
  let open Wallet_watcher in
  let position (p : Portfolio.position) =
    `Assoc
      [
        ("wallet", `String p.wallet);
        ("network", `String (Config.string_of_network p.network));
        ("asset", `String p.asset);
        ("amount", `Float p.amount);
        ("usd", json_float_option p.usd);
        ("detail", json_string_option p.detail);
        ("address", `String p.address);
      ]
  in
  let failure (f : Portfolio.failure) =
    `Assoc
      [
        ("wallet", `String f.wallet);
        ("network", `String (Config.string_of_network f.network));
        ("address", `String f.address);
        ("error", `String f.error);
      ]
  in
  `Assoc
    [
      ("positions", `List (List.map position portfolio.positions));
      ("failures", `List (List.map failure portfolio.failures));
      ( "prices",
        `Assoc
          (List.map
             (fun (asset, price) -> (asset, `Float price))
             portfolio.prices) );
      ("price_error", json_string_option portfolio.price_error);
      ("total_usd", json_float_option portfolio.total_usd);
      ("total_is_partial", `Bool portfolio.total_is_partial);
    ]

(* True when this stored day should not be fetched again. Malformed JSON is
   fetched again. *)
let keep_snapshot json =
  try
    let open Yojson.Safe.Util in
    let parsed = Yojson.Safe.from_string json in
    let partial = parsed |> member "total_is_partial" |> to_bool in
    let failures = parsed |> member "failures" |> to_list in
    (not partial) && failures = []
  with _ -> false

let snapshots_json () =
  Db.get_wallet_snapshots () >|= fun rows ->
  `List
    (List.map
       (fun (snapshot_date, balances, created_at) ->
         `Assoc
           [
             ("snapshot_date", `String snapshot_date);
             ("balances", Yojson.Safe.from_string balances);
             ("created_at", `String created_at);
           ])
       rows)

let sync_lock = Lwt_mutex.create ()

let sync_once () =
  Lwt_mutex.with_lock sync_lock (fun () ->
    match Sys.getenv_opt "WALLET_CONFIG" with
    | None | Some "" -> Lwt.return_unit
    | Some path ->
      Lwt.catch
        (fun () ->
          let wallets = Wallet_watcher.Config.load path in
          let date = snapshot_date () in
          Db.get_wallet_snapshot date >>= function
          | Some json when keep_snapshot json ->
            prerr_endline "wallet snapshot: today's complete snapshot kept";
            Lwt.return_unit
          | _ ->
            Wallet_watcher.Chain_api.fetch_all wallets >>= fun snapshot ->
            let portfolio = Wallet_watcher.Portfolio.of_snapshot snapshot in
            Db.save_wallet_snapshot ~snapshot_date:date
              ~balances_json:(Yojson.Safe.to_string (balances_json portfolio)))
        (function
        | Wallet_watcher.Config.Parse_error msg ->
          prerr_endline ("wallet config: " ^ msg);
          Lwt.return_unit
        | exn ->
          prerr_endline ("wallet snapshot failed: " ^ Printexc.to_string exn);
          Lwt.return_unit))

(* Rewrites [path] so wallet-watcher's parser accepts it. A missing file is
   created. An existing file that does not parse is left untouched. *)
let save_mapping path ~label ~network ~address =
  let open Wallet_watcher.Config in
  let label = String.trim label in
  let address = String.trim address in
  if label = "" then raise (Parse_error "label is empty");
  if String.trim address = "" then raise (Parse_error "address is empty");
  let net = network_of_string (String.trim network) in
  let wallets = if Sys.file_exists path then load path else [] in
  let found = ref false in
  let wallets =
    List.map
      (fun w ->
        if w.label <> label then w
        else (
          found := true;
          let addresses =
            List.filter (fun (n, _) -> n <> net) w.addresses @ [ (net, address) ]
          in
          { w with addresses }))
      wallets
  in
  let wallets =
    if !found then wallets else wallets @ [ { label; addresses = [ (net, address) ] } ]
  in
  let json =
    `Assoc
      [
        ( "wallets",
          `List
            (List.map
               (fun w ->
                 `Assoc
                   [
                     ("label", `String w.label);
                     ( "addresses",
                       `Assoc
                         (List.map
                            (fun (n, a) -> (string_of_network n, `String a))
                            w.addresses) );
                   ])
               wallets) );
      ]
  in
  let tmp = path ^ ".tmp" in
  Out_channel.with_open_bin tmp (fun oc ->
    Out_channel.output_string oc (Yojson.Safe.pretty_to_string json);
    Out_channel.output_char oc '\n');
  Sys.rename tmp path

type add_error =
  | Config_unset
  | Invalid of string
  | Write_failed of string

let add_address ~label ~network ~address =
  match Sys.getenv_opt "WALLET_CONFIG" with
  | None | Some "" -> Lwt.return (Error Config_unset)
  | Some path ->
    Lwt_mutex.with_lock sync_lock (fun () ->
      Lwt.catch
        (fun () ->
          save_mapping path ~label ~network ~address;
          let saved =
            Wallet_watcher.Config.string_of_network
              (Wallet_watcher.Config.network_of_string (String.trim network))
          in
          prerr_endline (Printf.sprintf "wallet config: saved %s (%s)" (String.trim label) saved);
          Db.delete_wallet_snapshot (snapshot_date ()) >|= fun () -> Ok saved)
        (function
        | Wallet_watcher.Config.Parse_error msg -> Lwt.return (Error (Invalid msg))
        | Sys_error msg -> Lwt.return (Error (Write_failed msg))
        | exn -> Lwt.return (Error (Write_failed (Printexc.to_string exn)))))
    >>= fun result ->
    (match result with Ok _ -> Lwt.async (fun () -> sync_once ()) | Error _ -> ());
    Lwt.return result

let add_address_body body =
  match
    (try Ok (Yojson.Safe.from_string body)
     with Yojson.Json_error msg -> Error (Invalid ("invalid JSON: " ^ msg)))
  with
  | Error _ as err -> Lwt.return err
  | Ok json ->
    let open Yojson.Safe.Util in
    let field name =
      match json |> member name with
      | `String value -> value
      | _ -> raise (Wallet_watcher.Config.Parse_error (name ^ " must be a string"))
    in
    Lwt.catch
      (fun () -> add_address ~label:(field "label") ~network:(field "network") ~address:(field "address"))
      (function
      | Wallet_watcher.Config.Parse_error msg -> Lwt.return (Error (Invalid msg))
      | exn -> Lwt.return (Error (Write_failed (Printexc.to_string exn))))

let start_daily_sync () =
  let rec run () =
    Lwt.catch sync_once (fun exn ->
      prerr_endline ("daily wallet sync failed: " ^ Printexc.to_string exn);
      Lwt.return_unit)
    >>= fun () ->
    Lwt_unix.sleep (seconds_until_next_day ()) >>= run
  in
  Lwt.async run
