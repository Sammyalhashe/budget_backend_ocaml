(* Encodes a wallet-watcher portfolio without calling the network. *)

open Budget_backend_lib

let failures = ref 0

let check name ~expected ~actual =
  let ok = expected = actual in
  if not ok then incr failures;
  Printf.printf "%-46s %s\n" name (if ok then "PASS" else "FAIL");
  if not ok then Printf.printf "    expected %s, got %s\n" expected actual

let check_bool name ~expected ~actual =
  check name ~expected:(string_of_bool expected) ~actual:(string_of_bool actual)

let position ~usd ~partial =
  let open Wallet_watcher in
  {
    Portfolio.positions =
      [
        {
          wallet = "Cold";
          network = Config.Bitcoin;
          asset = Config.btc;
          amount = 1.5;
          usd;
          detail = None;
          address = "bc1qexample";
        };
      ];
    failures =
      (if partial then
         [
           {
             wallet = "Hot";
             network = Config.Solana;
             address = "soladdr";
             error = "timeout";
           };
         ]
       else []);
    prices = [ (Config.btc, 50.0) ];
    price_error = None;
    total_usd = Some 100.0;
    total_is_partial = partial;
  }

let string_field json name =
  Yojson.Safe.Util.(json |> member name |> to_string)

let () =
  let open Yojson.Safe.Util in
  let partial = Wallet_snapshot.balances_json (position ~usd:(Some 100.0) ~partial:true) in
  check "partial snapshot records the failure" ~expected:"timeout"
    ~actual:(partial |> member "failures" |> to_list |> List.hd |> member "error" |> to_string);
  check "partial snapshot names the network" ~expected:"solana"
    ~actual:
      (partial |> member "failures" |> to_list |> List.hd |> member "network" |> to_string);
  check_bool "partial snapshot is not kept" ~expected:false
    ~actual:(Wallet_snapshot.keep_snapshot (Yojson.Safe.to_string partial));
  check "priced position keeps its asset" ~expected:"BTC"
    ~actual:
      (partial |> member "positions" |> to_list |> List.hd |> fun position ->
       string_field position "asset");
  let complete =
    Wallet_snapshot.balances_json (position ~usd:(Some 100.0) ~partial:false)
  in
  check_bool "complete snapshot is kept" ~expected:true
    ~actual:(Wallet_snapshot.keep_snapshot (Yojson.Safe.to_string complete));
  check_bool "malformed snapshot is fetched again" ~expected:false
    ~actual:(Wallet_snapshot.keep_snapshot "not-json");
  let path = Filename.temp_file "wallet-config" ".json" in
  Sys.remove path;
  let finally () = if Sys.file_exists path then Sys.remove path in
  Fun.protect ~finally (fun () ->
    Wallet_snapshot.save_mapping path ~label:" Cold " ~network:"Bitcoin"
      ~address:" bc1qexample ";
    let open Wallet_watcher.Config in
    let address_of ~label ~network =
      let wallet = List.find (fun w -> w.label = label) (load path) in
      List.assoc (network_of_string network) wallet.addresses
    in
    check "new file stores the trimmed address" ~expected:"bc1qexample"
      ~actual:(address_of ~label:"Cold" ~network:"bitcoin");
    Wallet_snapshot.save_mapping path ~label:"Cold" ~network:"solana"
      ~address:"sol1";
    check "same label gains a second network" ~expected:"sol1"
      ~actual:(address_of ~label:"Cold" ~network:"solana");
    check "first network stays" ~expected:"bc1qexample"
      ~actual:(address_of ~label:"Cold" ~network:"bitcoin");
    Wallet_snapshot.save_mapping path ~label:"Cold" ~network:"solana"
      ~address:"sol2";
    check "same network replaces the address" ~expected:"sol2"
      ~actual:(address_of ~label:"Cold" ~network:"solana");
    Wallet_snapshot.save_mapping path ~label:"Hot" ~network:"ethereum"
      ~address:"0xabc";
    check "a second label is added" ~expected:"0xabc"
      ~actual:(address_of ~label:"Hot" ~network:"ethereum");
    let before = In_channel.with_open_text path In_channel.input_all in
    let raised = ref false in
    (try
       Wallet_snapshot.save_mapping path ~label:"Cold" ~network:"nope"
         ~address:"x"
     with Parse_error _ -> raised := true);
    check_bool "unknown network is rejected" ~expected:true ~actual:!raised;
    check "rejected network leaves the file" ~expected:before
      ~actual:(In_channel.with_open_text path In_channel.input_all));
  if !failures > 0 then (
    Printf.printf "\n%d check(s) failed\n" !failures;
    exit 1)
