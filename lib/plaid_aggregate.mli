(** Merges one Plaid response per linked item. *)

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

(** [fields] are the array keys to concatenate. [expected] error codes do not
    fail the outcome on their own. *)
val combine :
  fields:string list -> expected:string list -> item_result list -> outcome
