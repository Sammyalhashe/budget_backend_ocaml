(** Thin client over the Plaid HTTP API.

    Every call raises {!Plaid_error} on a non-2xx response rather than
    returning Plaid's error object, which would otherwise parse as a success
    with empty fields. *)

exception
  Plaid_error of { status : int; error_code : string; error_message : string }

(** Public HTTPS URL Plaid posts webhooks to, from [PLAID_WEBHOOK_URL]. *)
val webhook_url : string option

(** Link token body before webhook and hosted-link fields. [products] is
    transactions. Investments sit in [required_if_supported_products]. *)
val link_token_fields : unit -> (string * Yojson.Safe.t) list

(** Creates a Link token. [hosted_link] requests a Plaid-hosted Link page and
    makes [hosted_link_url] available in the response. *)
val create_link_token :
  ?hosted_link:bool -> ?webhook:string -> unit -> Yojson.Safe.t Lwt.t

(** Whether a holdings error finishes the UTC day. [Finished] is a bank with
    no investments product or no investment accounts. [Retry] leaves the day
    open. *)
type holdings_failure =
  | Finished of string
  | Retry

val classify_holdings_failure : string -> holdings_failure

(** One offset page. [extras] lines up with the caller's extra array fields.
    [total] is Plaid's reported row count when the page carries one. *)
type page_batch = {
  rows : Yojson.Safe.t list;
  extras : Yojson.Safe.t list list;
  total : int option;
}

(** Walks [fetch offset] until a short page, a reached total, or [max_pages]. *)
val walk_pages :
  page_size:int ->
  max_pages:int ->
  (int -> page_batch) ->
  Yojson.Safe.t list * Yojson.Safe.t list list

(** Exchanges a public token, returning the raw response alongside the
    extracted [item_id] and [access_token]. *)
val exchange_public_token :
  string -> (Yojson.Safe.t * string * string) Lwt.t

(** Every page of [/transactions/get], concatenated in order. *)
val get_transactions :
  string -> string -> string -> Yojson.Safe.t Lwt.t

val get_investment_holdings : string -> Yojson.Safe.t Lwt.t

(** Every page of [/investments/transactions/get]. The result carries
    [investment_transactions], [securities], and [accounts]. *)
val get_investment_transactions :
  string -> string -> string -> Yojson.Safe.t Lwt.t

(** Link session results, used by the polling fallback to recover a public
    token when no webhook arrives. *)
val get_link_token_results : string -> Yojson.Safe.t Lwt.t

val get_webhook_verification_key : ?key_id:string -> unit -> Yojson.Safe.t Lwt.t
val get_accounts : string -> Yojson.Safe.t Lwt.t
