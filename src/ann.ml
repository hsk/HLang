(* 逆アセンブルへの注釈（Z80）。ラベル・コメント・範囲ごとのデータ形式を、別ファイル（.hla）に書いておく。

   書き方（1 行に 1 つ。# で始まる行は読み飛ばす。番地は 0x4010 か $4010。バンクのある ROM では 5:0x8000）:

     org     0x4000                  ROM の先頭の番地（--org があればそちら）
     mapper  ascii8                  バンク切り替えの ROM。ascii8 | ascii16 | sega
     bank    3-15 0xa000             バンク（3 か 3-15）が現れる番地。mapper の既定を上書きする
     label   0x4015 enemy_update     番地に名前。飛び先と、番地のオペランドを名前に置き換える
     label   0xf3ae LINL40           ROM の外（BIOS、RAM）の番地にも付けられる
     comment 0x4015 敵の更新ループ     その番地の行の前に ; つきで出す（同じ番地に何行でも）
     data    0x5000-0x50ff db        範囲（両端を含む）をデータとして出す。形式は下の表
     data    enemy_table ptr         ラベル（または番地）から、次のラベルの手前までをデータにする。
                                     次のラベルがなければ、次の data やバンクの終わりまで。表の終わりにはラベルを付ける
     file    0x4800 enemy.asm        --asm の出力で、この番地の行から先を別のファイルにする区切り（; --- FILE: enemy.asm ---）。
                                     hlc split で src/*.asm と main.asm（include の並び）に分け、hlc join で 1 本に戻せる
     entry   0x4010                  到達可能性の解析（--reach）の入口。何行でも書ける
     jtbl    0x5000 2 16             跳び表。基底番地、1 件のバイト数、件数。範囲でも書ける（jtbl 0x5000-0x501f 2）
                                     バイト数 1 は「基底 + バイト値」、2 はワードの値そのものが行き先番地。
                                     3 は各エントリが命令そのもの（jp 命令の並びなど）で、先頭を入口として辿る
     smc     0x4010 0x4020 op (E&7),(ix+E)
                                     自己書き換え。0x4010 の命令は、0x4020 のコードが実行時に書き換える。
                                     逆アセンブルではリテラルの命令でなく、後ろに書いたテンプレートの形で出す

   データの形式（後ろに 1 行の数を付けられる。data 0x5000-0x50ff dw 4）
     db       defb（既定 8 個）      text   defb（既定 16 個）。ASCII を後ろに添える
     dw       defw（既定 8 個）
     ptr      16 ビットの番地の表。ラベルがあれば名前で出す
     ptrbank  行き先のバンクを明示した番地の表（例: data 0x5000-0x501f ptrbank 4）
     別名: u8 = db、u16 = dw、addr = ptr

   ラベルかコメントのある番地では、データの行も区切る。

   オペランドを名前にするのは、jp call jr djnz の行き先、(番地) のメモリ参照、それに ld の 16 ビット即値
   （ld hl,表。自分で付けたラベルで、値が 0x100 以上のときだけ。同じ値の定数も名前になるので注意）。
   in out のポート番号は名前にしない。

   バンクのある ROM では、行き先が命令と同じバンクの窓にあれば同じバンク、そうでなければ、その番地に現れる
   バンクが 1 つだけのときに名前にする。いくつもある番地（切り替えて使う窓）は、数のまま出す。 *)

open Asm

exception Error of int * string          (* 行番号（0 は行に結びつかない）と内容 *)

let fail ln fmt = Printf.ksprintf (fun s -> raise (Error (ln, s))) fmt

type fmt = Db | Dw | Ptr | PtrBank of int | Text

type loc = int option * int              (* 書かれたとおりの番地: バンクと、Z80 の番地 *)

type start = Range of loc * loc | Open of loc | Name of string

type t = {
  org : int option;
  mapper : string option;
  banks : (int * int * int * int) list;      (* 行番号、バンクの下と上、現れる番地 *)
  labels : (int * loc * string) list;        (* 行番号つき。書いた順 *)
  comments : (int * loc * string) list;
  data : (int * start * fmt * int) list;     (* 行番号、範囲、形式、1 行の数（0 は既定） *)
  files : (int * loc * string) list;
  entries : (int * loc) list;                (* 行番号、到達可能性の解析の入口 *)
  jtbls : (int * loc * int * int) list;      (* 行番号、基底、1 件のバイト数、件数 *)
  smcs : (int * loc * loc * string) list;    (* 行番号、命令の番地、書き換え元の番地、テンプレート *)
}

let empty = { org = None; mapper = None; banks = []; labels = []; comments = []; data = []; files = [];
              entries = []; jtbls = []; smcs = [] }

(* ---- 数と名前 ---- *)

let num ln s =
  let s = String.trim s in
  let s = if s <> "" && s.[0] = '$' then "0x" ^ String.sub s 1 (String.length s - 1) else s in
  match int_of_string_opt s with Some v when v >= 0 -> v | _ -> fail ln "数が読めません: %s" s

let loc ln s : loc =
  let addr a = let v = num ln a in if v > 0xffff then fail ln "番地は 0xffff までです: %s" a else v in
  match String.split_on_char ':' s with
  | [ a ] -> None, addr a
  | [ b; a ] -> Some (num ln b), addr a
  | _ -> fail ln "番地は 0x4000 か 3:0xa000 のように書きます: %s" s

let is_ident c =
  (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c = '_' || c = '.' || c = '@'

(* 名前に使えない語（レジスタ・条件と、行の頭で意味を持つ語）。大文字小文字は区別しない *)
let reserved =
  Zma.regs
  @ [ "org"; "equ"; "if"; "else"; "elseif"; "endif"; "repeat"; "endr"; "macro"; "endm"; "scope"; "endscope"; "include";
      "binary_link"; "message"; "error"; "defb"; "defw"; "defd"; "defm"; "defs"; "db"; "dw"; "ds"; "byte"; "word";
      "space"; "align"; "fit" ]

let check_name ln n =
  if n = "" then fail ln "名前がありません";
  if not (String.for_all (fun c -> is_ident c && c <> '@') n) then fail ln "名前に使えるのは英数字と _ . です: %s" n;
  if n.[0] >= '0' && n.[0] <= '9' then fail ln "名前は数字で始められません: %s" n;
  if List.mem (String.lowercase_ascii n) reserved then fail ln "レジスタや命令と同じ名前は使えません: %s" n

let words s = List.filter (( <> ) "") (String.split_on_char ' ' (String.map (fun c -> if c = '\t' || c = '\r' then ' ' else c) s))

(* 行の先頭の語と、残り（前後の空白を除く） *)
let cut s =
  let s = String.trim s in
  let n = String.length s in
  let rec f i = if i >= n || s.[i] = ' ' || s.[i] = '\t' then i else f (i + 1) in
  let i = f 0 in
  String.sub s 0 i, String.trim (String.sub s i (n - i))

let mappers = [ "ascii8"; "ascii16"; "sega" ]

let is_address s = s <> "" && (s.[0] = '$' || (s.[0] >= '0' && s.[0] <= '9'))

let parse text =
  let t = ref empty in
  List.iteri (fun i line ->
      let ln = i + 1 in
      let line = String.trim line in
      if line <> "" && line.[0] <> '#' then begin
        let cmd, r = cut line in
        let a, rest = cut r in
        match cmd with
        | "org" -> t := { !t with org = Some (num ln a) }
        | "mapper" ->
          if not (List.mem a mappers) then fail ln "mapper は %s のどれか" (String.concat " " mappers);
          t := { !t with mapper = Some a }
        | "bank" ->
          let lo, hi = match String.split_on_char '-' a with
            | [ x ] -> num ln x, num ln x
            | [ x; y ] -> num ln x, num ln y
            | _ -> fail ln "bank は 3 か 3-15 のように書きます" in
          t := { !t with banks = (ln, lo, hi, num ln rest) :: !t.banks }
        | "label" ->
          check_name ln rest;
          t := { !t with labels = (ln, loc ln a, rest) :: !t.labels }
        | "comment" -> t := { !t with comments = (ln, loc ln a, rest) :: !t.comments }
        | "data" ->
          let fmt, per = match words rest with
            | "ptrbank" :: b :: r -> PtrBank (num ln b), (match r with n :: _ -> num ln n | [] -> 0)
            | [ "ptrbank" ] -> fail ln "ptrbank には行き先のバンクが必要です"
            | f :: r ->
              (match f with
               | "db" | "u8" -> Db | "dw" | "u16" -> Dw | "ptr" | "addr" -> Ptr | "text" -> Text
               | _ -> fail ln "形式は db dw ptr ptrbank text のどれか"),
              (match r with n :: _ -> num ln n | [] -> 0)
            | [] -> fail ln "形式がありません" in
          let st =
            if not (is_address a) then Name a
            else match String.split_on_char '-' a with
              | [ x ] -> Open (loc ln x)
              | [ x; y ] ->
                let ((b, lo) as x) = loc ln x and (b', hi) = loc ln y in
                let b' = if b' = None then b else b' in
                if b <> b' || hi < lo then fail ln "範囲は同じバンクの中で、下と上の順に書きます";
                Range (x, (b', hi))
              | _ -> fail ln "範囲は 0x5000-0x50ff のように書きます" in
          t := { !t with data = (ln, st, fmt, per) :: !t.data }
        | "file" ->
          if rest = "" || String.contains rest ' ' then fail ln "file 番地 名前（名前に空白は使えません）";
          t := { !t with files = (ln, loc ln a, rest) :: !t.files }
        | "entry" -> t := { !t with entries = (ln, loc ln a) :: !t.entries }
        | "jtbl" ->
          let size, count = match words rest with
            | [ sz ] ->                                   (* 範囲の形: jtbl 0x5000-0x501f 2 *)
              let sz = num ln sz in
              (match String.split_on_char '-' a with
               | [ x; y ] ->
                 let bytes = snd (loc ln y) - snd (loc ln x) + 1 in
                 if bytes <= 0 || bytes mod sz <> 0 then fail ln "範囲が 1 件のバイト数で割り切れません: %s" a;
                 sz, bytes / sz
               | _ -> fail ln "jtbl は 基底 バイト数 件数 か、範囲 バイト数 のように書きます")
            | [ sz; n ] -> num ln sz, num ln n
            | _ -> fail ln "jtbl は 基底 バイト数 件数 か、範囲 バイト数 のように書きます" in
          if size < 1 || size > 3 then fail ln "jtbl のバイト数は 1 か 2 か 3 です: %d" size;
          if count < 1 then fail ln "jtbl の件数は 1 以上です: %d" count;
          let base = match String.split_on_char '-' a with [ x; _ ] -> x | _ -> a in
          t := { !t with jtbls = (ln, loc ln base, size, count) :: !t.jtbls }
        | "smc" ->
          let w, tmpl = cut rest in
          if tmpl = "" then fail ln "smc は 番地 書き換え元の番地 テンプレート のように書きます";
          t := { !t with smcs = (ln, loc ln a, loc ln w, tmpl) :: !t.smcs }
        | _ -> fail ln "知らない行です: %s" cmd
      end)
    (String.split_on_char '\n' text);
  let t = !t in
  { t with banks = List.rev t.banks; labels = List.rev t.labels; comments = List.rev t.comments;
           data = List.rev t.data; files = List.rev t.files; entries = List.rev t.entries;
           jtbls = List.rev t.jtbls; smcs = List.rev t.smcs }

(* ---- ROM の配置 ----
   バンクがなければ、ROM 全体が org から 1 つ続く。あれば、同じ大きさのバンクに分けて、それぞれが現れる番地を持つ。
   番地は 1 つの整数（key）にして扱う: 上位がバンク + 1（ROM の外とバンクなしは 0）、下位 16 ビットが Z80 の番地 *)

type seg = { bank : int; off : int; len : int; base : int }       (* bank はバンクなしなら -1 *)

type layout = { segs : seg array; window : int }                  (* window: 1 つのバンクが占める番地の幅 *)

let key bank addr = ((bank + 1) lsl 16) lor addr
let bank_of k = (k lsr 16) - 1
let addr_of k = k land 0xffff
let banked l = l.segs.(0).bank >= 0

let layout t ?org ?mapper ~default_org size =
  let mapper = match mapper with Some m -> Some m | None -> t.mapper in
  match mapper with
  | None ->
    if t.banks <> [] then (let ln, _, _, _ = List.hd t.banks in fail ln "bank を書くには mapper が必要です");
    let org = match org, t.org with Some o, _ -> o | None, Some o -> o | None, None -> default_org in
    if org + size > 0x10000 then fail 0 "番地が 64KB を超えます（%d バイトを 0x%x から）。バンクのある ROM は mapper を指定してください" size org;
    { segs = [| { bank = -1; off = 0; len = size; base = org } |]; window = size }
  | Some m ->
    let window, base = match m with
      | "ascii8" -> 0x2000, (fun i -> if i < 3 then 0x4000 + 0x2000 * i else 0xa000)
      | "ascii16" -> 0x4000, (fun i -> if i = 0 then 0x4000 else 0x8000)
      | "sega" -> 0x4000, (fun i -> if i < 2 then 0x4000 * i else 0x8000)
      | _ -> fail 0 "mapper は %s のどれか: %s" (String.concat " " mappers) m in
    let n = max 1 ((size + window - 1) / window) in
    let segs = Array.init n (fun i ->
        let base = List.fold_left (fun b (_, lo, hi, a) -> if i >= lo && i <= hi then a else b) (base i) t.banks in
        if base + window > 0x10000 then fail 0 "バンク %d の番地 0x%x が 64KB を超えます" i base;
        { bank = i; off = i * window; len = min window (size - i * window); base }) in
    { segs; window }

(* その番地が窓に入るバンク *)
let holders l a = List.filter (fun s -> a >= s.base && a < s.base + l.window) (Array.to_list l.segs)

(* 注釈に書かれた番地を key にする *)
let key_of_loc l ln ((b, a) : loc) =
  match b with
  | Some b ->
    if not (banked l) then fail ln "バンクのない ROM では、バンクは書けません";
    if b >= Array.length l.segs then fail ln "バンク %d はありません（0 〜 %d）" b (Array.length l.segs - 1);
    let s = l.segs.(b) in
    if a < s.base || a >= s.base + l.window then fail ln "0x%04x はバンク %d の番地（0x%04x 〜 0x%04x）ではありません" a b s.base (s.base + l.window - 1);
    key b a
  | None ->
    if not (banked l) then a
    else match holders l a with
      | [] -> a
      | [ s ] -> key s.bank a
      | s :: _ -> fail ln "0x%04x はいくつものバンクが現れる番地です。%d:0x%04x のようにバンクを書いてください" a s.bank a

let pos_of_key l k =
  let a = addr_of k in
  let within s = if a >= s.base && a < s.base + s.len then Some (s.off + a - s.base) else None in
  if banked l then (if bank_of k < 0 then None else within l.segs.(bank_of k))
  else within l.segs.(0)

(* 命令（バンク s の中）が指す番地 v の key。どのバンクか決まらなければ None *)
let refer l s v =
  if v >= s.base && v < s.base + l.window then Some (if banked l then key s.bank v else v)
  else if not (banked l) then Some v
  else match holders l v with
    | [] -> Some v
    | [ h ] -> Some (key h.bank v)
    | _ -> None

(* 表示用の番地（4015 か 03:a000）。バンクは 10 進 *)
let where k = if bank_of k < 0 then Printf.sprintf "%04x" (addr_of k) else Printf.sprintf "%02d:%04x" (bank_of k) (addr_of k)
let auto_name k = if bank_of k < 0 then Printf.sprintf "L%04x" (addr_of k) else Printf.sprintf "L%02d_%04x" (bank_of k) (addr_of k)

(* ---- ラベル・コメント・データの範囲を、配置に合わせて引ける形にする ---- *)

type resolved = {
  names : (int, string) Hashtbl.t;
  notes : (int, string list) Hashtbl.t;                  (* 新しいものが先 *)
  ranges : (int * int * fmt * int) list;                 (* ファイルの位置 [下, 上)、形式、1 行の数 *)
  cuts : (int, string) Hashtbl.t;                        (* ファイルの区切り。key と名前 *)
  entries : int list;                                    (* 到達可能性の解析の入口（key） *)
  jtbls : (int * int * int) list;                        (* 跳び表: 基底（key）、1 件のバイト数、件数 *)
  smcs : (int, int * string) Hashtbl.t;                  (* 自己書き換え: 命令の key -> 書き換え元の key とテンプレート *)
}

(* extra は、注釈の外で指定したデータの範囲（番地の [下, 上)。--db） *)
let resolve t l ~extra =
  let names = Hashtbl.create 64 and used = Hashtbl.create 64 in
  List.iter (fun (ln, a, n) ->
      let k = key_of_loc l ln a in
      let low = String.lowercase_ascii n in                (* 本物の ZMA は大文字と小文字を区別しない *)
      (match Hashtbl.find_opt used low with
       | Some k' when k' <> k -> fail ln "名前 %s は、%s にも付いています" n (where k')
       | _ -> ());
      (match Hashtbl.find_opt names k with Some o -> Hashtbl.remove used (String.lowercase_ascii o) | None -> ());
      Hashtbl.replace used low k;
      Hashtbl.replace names k n) t.labels;
  let notes = Hashtbl.create 64 in
  List.iter (fun (ln, a, c) ->
      let k = key_of_loc l ln a in
      Hashtbl.replace notes k (c :: Option.value (Hashtbl.find_opt notes k) ~default:[])) t.comments;
  let cuts = Hashtbl.create 16 in
  List.iter (fun (ln, a, n) -> Hashtbl.replace cuts (key_of_loc l ln a) n) t.files;
  let pos ln k = match pos_of_key l k with Some p -> p | None -> fail ln "ROM の外の番地です: %s" (where k) in
  let closed = ref [] and opens = ref [] in
  List.iter (fun (ln, st, fmt, per) ->
      match st with
      | Range (a, b) ->
        closed := (pos ln (key_of_loc l ln a), pos ln (key_of_loc l ln b) + 1, fmt, per) :: !closed
      | Open a -> opens := (pos ln (key_of_loc l ln a), fmt, per) :: !opens
      | Name n ->
        let k = match Hashtbl.fold (fun k m r -> if m = n then Some k else r) names None with
          | Some k -> k
          | None -> fail ln "ラベルがありません: %s" n in
        opens := (pos ln k, fmt, per) :: !opens) t.data;
  List.iter (fun (lo, hi) ->
      Array.iter (fun s ->
          let x = max lo s.base and y = min hi (s.base + s.len) in
          if x < y then closed := (s.off + x - s.base, s.off + y - s.base, Db, 0) :: !closed) l.segs) extra;
  let stops =
    Hashtbl.fold (fun k _ r -> match pos_of_key l k with Some p -> p :: r | None -> r) names []
    @ List.map (fun (lo, _, _, _) -> lo) !closed @ List.map (fun (lo, _, _) -> lo) !opens in
  let opened = List.map (fun (lo, fmt, per) ->
      lo, List.fold_left (fun m x -> if x > lo then min m x else m) max_int stops, fmt, per) !opens in
  let smcs = Hashtbl.create 16 in
  List.iter (fun (ln, a, w, tmpl) ->
      Hashtbl.replace smcs (key_of_loc l ln a) (key_of_loc l ln w, tmpl)) t.smcs;
  { names; notes; ranges = List.sort compare (!closed @ opened); cuts;
    entries = List.map (fun (ln, a) -> key_of_loc l ln a) t.entries;
    jtbls = List.map (fun (ln, a, sz, n) -> key_of_loc l ln a, sz, n) t.jtbls;
    smcs }

(* ---- 命令のオペランド ---- *)

type use = Jump | Mem | Imm               (* 飛び先、メモリ参照、16 ビット即値 *)

(* 番地を表すかもしれないオペランドを f に渡し、Some 名前 なら置き換える *)
let rewrite f (op, args) =
  let sub use v keep = match f use v with Some n -> I (Sym n) | None -> keep in
  let args = match op, args with
    | ("in" | "out"), _ -> args
    | ("jp" | "call" | "jr" | "djnz"), _ ->
      (match List.rev args with
       | (I (Num v) as a) :: r -> List.rev (sub Jump v a :: r)
       | _ -> args)
    | "ld", [ R (("bc" | "de" | "hl" | "sp" | "ix" | "iy") as r); (I (Num v) as a) ] -> [ R r; sub Imm v a ]
    | _ ->
      List.map (function
          | M (I (Num v)) as a -> (match f Mem v with Some n -> M (I (Sym n)) | None -> a)
          | a -> a) args
  in
  op, args

(* ---- 逆アセンブル ---- *)

(* MSX の BIOS とポートの名前（行末の注記に使う） *)
let hint outside = function
  | Ins (("call" | "jp"), args) ->
    (match List.rev args with
     | I (Num v) :: _ when outside v -> Option.map (fun n -> "BIOS " ^ n) (List.assoc_opt v Dis.bios)
     | _ -> None)
  | Ins (("in" | "out"), args) ->
    List.find_map (function M (I (Num p)) -> List.assoc_opt p Dis.ports | _ -> None) args
  | _ -> None

type piece =
  | Code of int * seg * line * int                     (* ファイルの位置、バンク、命令、長さ *)
  | Bad of int * seg                                   (* 命令として読めないバイト *)
  | Block of int * int * seg * fmt * int               (* データの区間 [下, 上) *)

let size_of = function Db | Text -> 1 | Dw | Ptr | PtrBank _ -> 2

let per_of fmt per = if per > 0 then per else match fmt with Text -> 16 | _ -> 8

(* rom の [from, stop) を、命令とデータの区間に分ける *)
let pieces l (r : resolved) rom ~from ~stop =
  let out = ref [] in
  let add x = out := x :: !out in
  Array.iter (fun s ->
      let p = ref (max from s.off) and send = min stop (s.off + s.len) in
      while !p < send do
        match List.find_opt (fun (lo, hi, _, _) -> lo <= !p && !p < hi) r.ranges with
        | Some (_, hi, fmt, per) ->
          let e = min hi send in
          add (Block (!p, e, s, fmt, per));
          p := e
        | None ->
          let e = List.fold_left (fun m (lo, _, _, _) -> if lo > !p then min m lo else m) send r.ranges in
          while !p < e do
            let at = !p in
            let pc = s.base + at - s.off in
            let rd a =
              let q = at + ((a - pc) land 0xffff) in
              if q >= e then raise Exit else Char.code rom.[q] in
            let ins = match Dis.dis rd pc with
              | (Ins (op, args) as i), n ->
                (* 番地が 0 や 0xffff をまたぐ相対ジャンプは、組み立て直せないので命令にしない *)
                let wraps = (op = "jr" || op = "djnz")
                            && (match List.rev args with I (Num v) :: _ -> abs (v - pc) > 200 | _ -> false) in
                if wraps then None else Some (i, n)
              | _ -> None
              | exception Exit -> None in
            (match ins with
             | Some (i, n) -> add (Code (at, s, i, n)); p := at + n
             | None -> add (Bad (at, s)); p := at + 1)
          done
      done) l.segs;
  List.rev !out

(* rom の [from, stop)（ファイルの位置）を逆アセンブルして、行の並びと、出せなかった注釈の警告を返す。
   asm なら ZMA の書き方で、組み立て直せる形にする *)
let run t ?(asm = false) ?(auto = true) ?(bank_files = false) ?org ?mapper ?(default_org = 0) ?(data = [])
    ?(from = 0) ?stop rom =
  let l = layout t ?org ?mapper ~default_org (String.length rom) in
  let r = resolve t l ~extra:data in
  let stop = min (Option.value stop ~default:(String.length rom)) (String.length rom) in
  let ps = pieces l r rom ~from ~stop in
  let key_at s p = let a = s.base + p - s.off in if banked l then key s.bank a else a in
  let value p w = if w = 1 then Char.code rom.[p] else Char.code rom.[p] lor (Char.code rom.[p + 1] lsl 8) in
  (* 表の項目が指す番地の key *)
  let entry s fmt v =
    match fmt with
    | Ptr -> refer l s v
    | PtrBank b ->
      if b < Array.length l.segs && v >= l.segs.(b).base && v < l.segs.(b).base + l.window then
        Some (if banked l then key b v else v)
      else None
    | _ -> None in
  (* 1 回目: 行の頭になれる番地（head）と、参照される番地（wanted）を集める *)
  let head = Hashtbl.create 8192 and wanted = Hashtbl.create 1024 in
  let want k = Hashtbl.replace wanted k () in
  let after = ref false in                  (* 前の命令が、無条件に先へ飛ぶ *)
  let region_end = ref (-1) in
  let in_data = ref (-1) in                 (* 直前がデータなら、そのバンク *)
  List.iter (fun piece ->
      let prev_data = !in_data in
      in_data := (match piece with Block (_, _, s, _, _) -> s.off | _ -> -1);
      match piece with
      | Code (p, s, Ins (op, args), n) ->
        let k = key_at s p in
        Hashtbl.replace head k ();
        if !after || !region_end <> p then want k;
        after := (match op, args with
            | ("jp" | "jr"), ([ I _ ] | [ M _ ]) -> true
            | ("ret" | "reti" | "retn"), [] -> true
            | _ -> false);
        region_end := p + n;
        ignore (rewrite (fun use v ->
            if use <> Imm then Option.iter want (refer l s v);
            None) (op, args))
      | Code _ -> ()
      | Bad (p, s) -> Hashtbl.replace head (key_at s p) (); region_end := p + 1; after := false
      | Block (p, e, s, fmt, _) ->
        (* データの範囲が続くときは、初めの 1 つだけ（取り出すと 1 つにまとまることがあるので） *)
        if prev_data <> s.off then want (key_at s p);
        let sz = size_of fmt in
        let q = ref p in
        while !q + sz <= e do
          Hashtbl.replace head (key_at s !q) ();
          if sz = 2 then Option.iter want (entry s fmt (value !q 2));
          q := !q + sz
        done;
        for i = !q to e - 1 do Hashtbl.replace head (key_at s i) () done;
        region_end := -1; after := false) ps;
  let names = Hashtbl.copy r.names in
  if auto then begin
    let taken = Hashtbl.create 64 in
    Hashtbl.iter (fun _ n -> Hashtbl.replace taken (String.lowercase_ascii n) ()) r.names;
    Hashtbl.iter (fun k () ->
        let n = auto_name k in
        if Hashtbl.mem head k && not (Hashtbl.mem names k) && not (Hashtbl.mem taken (String.lowercase_ascii n)) then
          Hashtbl.replace names k n) wanted
  end;
  (* 2 回目: 行にする *)
  let out = ref [] in
  let line s = out := s :: !out in
  let cuts = Hashtbl.copy r.cuts in
  if bank_files then
    Array.iter (fun s ->
        if s.off >= from && s.off < stop then begin
          let k = key_at s s.off in
          if not (Hashtbl.mem cuts k) then Hashtbl.replace cuts k (Printf.sprintf "bank%02d.asm" (max 0 s.bank))
        end) l.segs;
  let used_name = Hashtbl.create 16 in
  let sep k =
    if asm then
      match Hashtbl.find_opt cuts k with
      | Some n when not (Hashtbl.mem used_name n) -> Hashtbl.replace used_name n (); line ("; --- FILE: " ^ n ^ " ---")
      | _ -> () in
  let marked k = Hashtbl.mem names k || Hashtbl.mem r.notes k || (asm && Hashtbl.mem cuts k) in
  let top k =
    (match Hashtbl.find_opt r.notes k with
     | Some cs -> List.iter (fun c -> line (if c = "" then ";" else "; " ^ c)) (List.rev cs)
     | None -> ());
    match Hashtbl.find_opt names k with Some n -> line (n ^ ":") | None -> () in
  let next_org = ref (-1) in                  (* asm: org なしで続けてよい番地 *)
  let begin_at s p len =
    if asm then begin
      let a = s.base + p - s.off in
      if !next_org <> a then line (Printf.sprintf "    org 0x%04x" a);
      next_org := a + len
    end in
  let hex p n = String.concat " " (List.init n (fun i -> Printf.sprintf "%02x" (Char.code rom.[p + i]))) in
  let row k p n text note =
    if asm then line (Printf.sprintf "%-32s; %s: %s" text (where k) note)
    else line (Printf.sprintf "%s  %-12s%s%s" (where k) (if n = 0 then "" else hex p n) text
                 (if note = "" then "" else "  ; " ^ note)) in
  if asm then begin
    (* 注釈を取り出すとき（extract）に使う配置の指定 *)
    let layout_line fmt = Printf.ksprintf (fun s -> line ("; @layout " ^ s)) fmt in
    (match (match mapper with Some m -> Some m | None -> t.mapper) with
     | Some m ->
       layout_line "mapper %s" m;
       List.iter (fun (_, lo, hi, a) -> layout_line "bank %d-%d 0x%04x" lo hi a) t.banks
     | None -> layout_line "org 0x%04x" l.segs.(0).base);
    (* 先頭の org は、定義（:=）より前に置く *)
    (match ps with
     | (Code (p, s, _, _) | Bad (p, s) | Block (p, _, s, _, _)) :: _ when not (Hashtbl.mem cuts (key_at s p)) ->
       let a = s.base + p - s.off in
       line (Printf.sprintf "    org 0x%04x" a); next_org := a
     | _ -> ());
    (* 行の頭に置けないラベル（ROM の外、出す範囲の外、命令の途中）は、名前 := 値 で定義する *)
    let eq = Hashtbl.fold (fun k n acc ->
        let placed = Hashtbl.mem head k in
        if placed then acc else (k, n) :: acc) r.names [] in
    List.iter (fun (k, n) ->
        line (Printf.sprintf "%-32s; @%s" (Printf.sprintf "%s := 0x%04x" n (addr_of k)) (where k))) (List.sort compare eq)
  end;
  let name_of k = Hashtbl.find_opt names k in
  let rec emit_data p e s fmt per =
    let sz = size_of fmt in
    let per = per_of fmt per in
    let body = p + (e - p) / sz * sz in
    let q = ref p in
    while !q < body do
      let k = key_at s !q in
      sep k;
      let first = !q in
      let items = ref [] and n = ref 0 and go = ref true in
      while !go do
        items := !q :: !items; incr n; q := !q + sz;
        if !n >= per || !q >= body || marked (key_at s !q) then go := false
      done;
      let items = List.rev !items in
      begin_at s first (!q - first);
      top k;
      let one p =
        let v = value p sz in
        if sz = 1 then Num v
        else match Option.bind (entry s fmt v) name_of with Some n -> Sym n | None -> Num v in
      let es = List.map one items in
      let word e = match e with
        | Num v -> Printf.sprintf (if sz = 1 then "0x%02x" else "0x%04x") v
        | e -> show_e e in
      let text = Printf.sprintf "    %s %s"
          (if sz = 1 then (if asm then "defb" else "db") else if asm then "defw" else "dw")
          (String.concat "," (List.map word es)) in
      let note = match fmt with
        | Text ->
          "\"" ^ String.concat "" (List.map (fun p ->
              let c = rom.[p] in if c >= ' ' && c <= '~' && c <> ';' && c <> '"' then String.make 1 c else ".") items) ^ "\""
        | Ptr -> "@ptr"
        | PtrBank b -> Printf.sprintf "@ptrbank %d" b
        | _ -> "" in
      row k first 0 text note
    done;
    if body < e then emit_data body e s Db 0 in
  let outside v = Array.for_all (fun s -> v < s.base || v >= s.base + l.window) l.segs in
  List.iter (function
      | Code (p, s, (Ins ins as i), n) ->
        let k = key_at s p in
        sep k;
        begin_at s p n;
        top k;
        let ins' = rewrite (fun use v ->
            match refer l s v with
            | None -> None
            | Some t ->
              (match use with
               | Imm -> if v >= 0x100 then Hashtbl.find_opt r.names t else None
               | _ -> name_of t)) ins in
        let note = match hint outside i with
          | Some h when ins' = ins || fst ins = "in" || fst ins = "out" -> h
          | _ -> "" in
        let text = show ~z:asm (Ins ins') in
        let smc = Hashtbl.find_opt r.smcs k in
        if asm then begin
          (* 本物の ZMA（1.0.19）には im がないので、バイトで書いて、命令はコメントに残す *)
          let text, note =
            if fst ins = "im" then
              Printf.sprintf "    defb 0x%02x,0x%02x" (Char.code rom.[p]) (Char.code rom.[p + 1]), show_ins ins
            else text, note in
          (* 自己書き換えの命令は、組み立て直せるよう命令のまま出し、テンプレートはコメントに残す *)
          let note = match smc with
            | Some (_, tmpl) -> (if note = "" then "" else note ^ "  ") ^ "SMC: " ^ tmpl
            | None -> note in
          row k p n text (hex p n ^ (if note = "" then "" else "  " ^ note))
        end
        else (match smc with
          (* 読むための形では、リテラルでなくテンプレートで出す。もとの命令は注記に残す *)
          | Some (_, tmpl) ->
            row k p n ("    " ^ tmpl)
              ((if note = "" then "" else note ^ "  ") ^ "自己書き換え（もとは " ^ show_ins ins ^ "）")
          | None -> row k p n text note)
      | Code _ -> ()
      | Bad (p, s) ->
        let k = key_at s p in
        sep k;
        begin_at s p 1;
        top k;
        let text = Printf.sprintf "    %s 0x%02x" (if asm then "defb" else "db") (Char.code rom.[p]) in
        row k p (if asm then 0 else 1) text "(命令でない)"
      | Block (p, e, s, fmt, per) -> emit_data p e s fmt per) ps;
  (* 命令の途中などに付けたコメントや区切りは、出す行がないので知らせる *)
  let warn = ref [] in
  let lost what k =
    match pos_of_key l k with
    | Some p when p >= from && p < stop && not (Hashtbl.mem head k) ->
      warn := Printf.sprintf "%s は行の頭でないので、%s を出せません" (where k) what :: !warn
    | None -> warn := Printf.sprintf "%s は ROM の外なので、%s を出せません" (where k) what :: !warn
    | _ -> () in
  Hashtbl.iter (fun k _ -> lost "コメント" k) r.notes;
  Hashtbl.iter (fun k _ -> lost "file の区切り" k) r.cuts;
  List.rev !out, List.sort compare !warn

(* ---- 改名 ---- *)

(* 1 行の中の、文字列と ; のコメントの外にある名前 old を、まるごと一致するものだけ nw にする。個数も返す *)
let rename_line ~old ~nw line =
  let n = String.length line in
  let b = Buffer.create n and cnt = ref 0 in
  let i = ref 0 and quote = ref false and fin = ref false in
  while !i < n && not !fin do
    let c = line.[!i] in
    if !quote then begin
      Buffer.add_char b c; if c = '"' then quote := false; incr i
    end else if Zma.is_char line !i then begin Buffer.add_string b (String.sub line !i 3); i := !i + 3 end
    else if c = '"' then begin Buffer.add_char b c; quote := true; incr i end
    else if c = ';' then begin Buffer.add_string b (String.sub line !i (n - !i)); fin := true end
    else if is_ident c then begin
      let j = ref !i in
      while !j < n && is_ident line.[!j] do incr j done;
      let w = String.sub line !i (!j - !i) in
      if w = old then (Buffer.add_string b nw; incr cnt) else Buffer.add_string b w;
      i := !j
    end else begin Buffer.add_char b c; incr i end
  done;
  Buffer.contents b, !cnt

(* ソース（.asm）の改名。コメントと文字列の中は、そのまま残す *)
let rename_source ~old ~nw text =
  check_name 0 nw;
  let cnt = ref 0 in
  let lines = List.map (fun l -> let l, k = rename_line ~old ~nw l in cnt := !cnt + k; l)
      (String.split_on_char '\n' text) in
  String.concat "\n" lines, !cnt

(* 注釈ファイルの改名。label 行の名前と、名前で範囲を指定した data 行を変える。comment 行や # の行は触らない。
   新しい名前が別のラベルで使われていれば Error *)
let rename_ann ~old ~nw text =
  check_name 0 nw;
  let cnt = ref 0 in
  let lines = String.split_on_char '\n' text in
  List.iteri (fun i l ->
      match words l with
      | "label" :: _ :: n :: _ when String.lowercase_ascii n = String.lowercase_ascii nw && n <> old ->
        fail (i + 1) "%s は、もうラベルにあります" n
      | _ -> ()) lines;
  let lines = List.map (fun l ->
      match words l with
      | "label" :: a :: [ n ] when n = old -> incr cnt; Printf.sprintf "label   %s %s" a nw
      | "data" :: n :: rest when n = old -> incr cnt; String.concat " " (("data   " :: nw :: rest))
      | _ -> l) lines in
  String.concat "\n" lines, !cnt

(* ---- ファイルの分割と結合 ----
   1 本の .asm の中の "; --- FILE: 名前 ---" を区切りにして、区切りの前（main）と名前ごとの本体に分ける。
   main の末尾に include "名前" を並べる。join はその逆（include を、区切りの行つきで展開する） *)

let file_header line =
  match words line with
  | [ ";"; "---"; "FILE:"; name; "---" ] -> Some name
  | _ -> None

let lines_of text =
  let ls = String.split_on_char '\n' text in
  match List.rev ls with "" :: r -> List.rev r | _ -> ls       (* 末尾の改行ぶん *)

let split text =
  let main = Buffer.create 4096 and parts = ref [] and cur = ref None in
  List.iter (fun l ->
      match file_header l with
      | Some n ->
        if List.mem_assoc n !parts then fail 0 "FILE: %s が 2 回あります" n;
        if Filename.basename n <> n || n = "main.asm" || n = "." || n = ".." then fail 0 "FILE の名前に使えません: %s" n;
        let b = Buffer.create 4096 in
        parts := (n, b) :: !parts; cur := Some b
      | None ->
        let b = match !cur with Some b -> b | None -> main in
        Buffer.add_string b l; Buffer.add_char b '\n') (lines_of text);
  let parts = List.rev !parts in
  List.iter (fun (n, _) -> Buffer.add_string main (Printf.sprintf "include \"%s\"\n" n)) parts;
  Buffer.contents main, List.map (fun (n, b) -> n, Buffer.contents b) parts

let join ~read main =
  let used = Hashtbl.create 16 and out = Buffer.create 65536 in
  List.iteri (fun i l ->
      let w, r = cut l in
      let n = String.length r in
      if w = "include" && n >= 2 && r.[0] = '"' && r.[n - 1] = '"' then begin
        let f = String.sub r 1 (n - 2) in
        if Hashtbl.mem used f then fail (i + 1) "%s はすでに展開されています" f;
        Hashtbl.replace used f ();
        Buffer.add_string out ("; --- FILE: " ^ f ^ " ---\n");
        Buffer.add_string out (read f)
      end else (Buffer.add_string out l; Buffer.add_char out '\n')) (lines_of main);
  Buffer.contents out

(* ---- --asm の出力（編集したもの）から注釈を取り出す ----

   読み取るもの
     名前:                    ラベル（L + 番地のままの自動の名前は除く）。名前: 命令 と同じ行に書いてもよい
     名前 := 値  ; @番地       ラベル（ROM の外や、命令の途中の番地。; @ がなければ値を番地とする）
     ; 文                     その次の行（番地つき）のコメント
     命令 ; 番地: ... ; 文     行の後ろの 2 つ目の ; 以降も、その行のコメント（作り直すと行の前に出る）
     defb defw の行の連なり    データの範囲。@ptr か名前のある defw は ptr、"..." つきの defb は text、@ptrbank は ptrbank
     ; @layout ...            org、mapper、bank の行
     ; --- FILE: 名前 ---      file の行
   古い注釈の # の行と、.asm に @layout がないときの org mapper bank の行は残す。 *)

(* 行の中の "; 番地: " を探す。(その ; の位置, 番地, 番地の後ろの位置) *)
let find_addr line =
  let n = String.length line in
  let is_hex c = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') in
  let digit c = c >= '0' && c <= '9' in
  let all p i k = i + k <= n && (let ok = ref true in for j = i to i + k - 1 do if not (p line.[j]) then ok := false done; !ok) in
  let at i =                 (* i から番地: が始まるか *)
    let word j = if all is_hex j 4 && j + 4 < n && line.[j + 4] = ':' then Some (int_of_string ("0x" ^ String.sub line j 4), j + 5) else None in
    let rec digits j = if j < n && digit line.[j] then digits (j + 1) else j in
    let j = digits i in
    if j > i && j - i <= 3 && j < n && line.[j] = ':' && (match word (j + 1) with Some _ -> true | None -> false) then
      Option.map (fun (a, e) -> (Some (int_of_string (String.sub line i (j - i))), a), e) (word (j + 1))
    else Option.map (fun (a, e) -> (None, a), e) (word i) in
  let rec go i =
    if i + 2 > n then None
    else if line.[i] = ';' && line.[i + 1] = ' ' then
      match at (i + 2) with Some (a, e) -> Some (i, a, e) | None -> go (i + 1)
    else go (i + 1) in
  go 0

(* 取り出した番地を注釈の書き方にする *)
let adr ((b, a) : loc) = match b with Some b -> Printf.sprintf "%d:0x%04x" b a | None -> Printf.sprintf "0x%04x" a

let is_auto n ((b, a) : loc) = n = auto_name (match b with Some b -> key b a | None -> a)

type chunk = { lo : loc; mutable nxt : int; wide : bool; mutable rows : int; mutable most : int;
               mutable last : int; mutable full : int option; ptr : bool; text : bool; pbank : int option }

let ident_prefix s =
  let n = String.length s in
  let j = ref 0 in
  while !j < n && is_ident s.[!j] do incr j done;
  !j

(* 行の後ろの ; より後ろ（なければ ""） *)
let after_semi s =
  match String.index_opt s ';' with
  | Some i -> String.trim (String.sub s (i + 1) (String.length s - i - 1))
  | None -> ""

let before_semi s = match String.index_opt s ';' with Some i -> String.trim (String.sub s 0 i) | None -> String.trim s

let extract ?(old = "") src =
  let labels = ref [] and comments = ref [] and files = ref [] and layouts = ref [] in
  let chunks = ref [] and cur = ref None in
  let pend_c = ref [] and pend_l = ref [] and pend_f = ref None in
  let add_label n a = if not (is_auto n a) then labels := (a, n) :: !labels in
  let finish () = (match !cur with Some c -> chunks := c :: !chunks | None -> ()); cur := None in
  List.iter (fun line ->
      let tr = String.trim line in
      if tr = "" then ()
      else if file_header tr <> None then pend_f := file_header tr
      else if String.starts_with ~prefix:"; @layout " tr then
        layouts := String.sub tr 10 (String.length tr - 10) :: !layouts
      else if tr.[0] = ';' then pend_c := String.trim (String.sub tr 1 (String.length tr - 1)) :: !pend_c
      else match find_addr line with
        | Some (semi, ((_, a) as at), e) when String.trim (String.sub line 0 semi) <> "" ->
          let before = String.trim (String.sub line 0 semi) in
          let tail = String.sub line e (String.length line - e) in
          let note = before_semi tail and trailing = after_semi tail in
          let inline, rest =
            let j = ident_prefix before in
            if j > 0 && j < String.length before && before.[j] = ':' then
              [ String.sub before 0 j ], String.trim (String.sub before (j + 1) (String.length before - j - 1))
            else [], before in
          let here = List.rev !pend_l @ inline in
          pend_l := [];
          (match !pend_f with Some n -> files := (at, n) :: !files; pend_f := None | None -> ());
          List.iter (fun n -> add_label n at) here;
          List.iter (fun c -> comments := (at, c) :: !comments) (List.rev !pend_c);
          pend_c := [];
          (* ラベルかコメントのある行は、データの行がそこで区切られる *)
          let marked = here <> [] || trailing <> "" || List.exists (fun (a', _) -> a' = at) !comments in
          if trailing <> "" then comments := (at, trailing) :: !comments;
          let dir, ops = cut rest in
          let dir = String.lowercase_ascii dir in
          let wide = dir = "defw" || dir = "dw" in
          (* データの行のコメントは、空か "文字" か @ で始まる。命令の行（機械語が並ぶ）の defb は、データにしない *)
          let is_data = note = "" || note.[0] = '"' || note.[0] = '@' in
          if (wide || dir = "defb" || dir = "db") && is_data then begin
            let ops = Zma.split ops in
            let cnt = List.length ops in
            let sz = if wide then 2 else 1 in
            let text = (not wide) && String.starts_with ~prefix:"\"" note in
            let pbank =
              if String.starts_with ~prefix:"@ptrbank " note then
                int_of_string_opt (String.trim (String.sub note 9 (String.length note - 9)))
              else None in
            let ptr = wide && pbank = None
                      && (note = "@ptr" || List.exists (fun o -> o <> "" && not (is_address o)) ops) in
            match !cur with
            (* 作り直すと同じ行の並びになるときだけ、1 つの範囲にまとめる。ラベルのない所で行が切れるのは、
               前の行が 1 行の数（= 範囲の中の最大の個数）だけ並んだときに限る *)
            | Some c when c.wide = wide && c.text = text && fst c.lo = fst at && c.nxt = a && c.pbank = pbank && c.ptr = ptr
                          && (let p = max c.most cnt in
                              (c.full = None || c.full = Some p) && (marked || c.last = p)) ->
              if not marked then c.full <- Some (max c.most cnt);
              c.nxt <- c.nxt + cnt * sz; c.rows <- c.rows + 1; c.most <- max c.most cnt; c.last <- cnt
            | _ ->
              finish ();
              cur := Some { lo = at; nxt = a + cnt * sz; wide; rows = 1; most = cnt; last = cnt; full = None; ptr; text; pbank }
          end else finish ()
        | _ ->
          let code = before_semi tr and comment = after_semi tr in
          let j = ident_prefix code in
          let rest = if j > 0 then String.trim (String.sub code j (String.length code - j)) else "" in
          if j > 0 && rest = ":" then begin
            pend_l := String.sub code 0 j :: !pend_l;
            if comment <> "" then pend_c := comment :: !pend_c
          end else if j > 0 && String.starts_with ~prefix:":=" rest then begin
            let v = String.trim (String.sub rest 2 (String.length rest - 2)) in
            let marked =                 (* ; @番地 か ; @バンク:番地 *)
              if comment <> "" && comment.[0] = '@' then
                let w = fst (cut (String.sub comment 1 (String.length comment - 1))) in
                match String.split_on_char ':' w with
                | [ a ] -> Option.map (fun a -> (None, a)) (int_of_string_opt ("0x" ^ a))
                | [ b; a ] ->
                  (match int_of_string_opt b, int_of_string_opt ("0x" ^ a) with
                   | Some b, Some a -> Some (Some b, a)
                   | _ -> None)
                | _ -> None
              else None in
            (* 値を書き換えたときは、値のほうを使う *)
            match int_of_string_opt (if v <> "" && v.[0] = '$' then "0x" ^ String.sub v 1 (String.length v - 1) else v) with
            | Some v ->
              let at = match marked with Some ((_, a) as m) when a = v -> m | _ -> None, v in
              add_label (String.sub code 0 j) at
            | None -> ()
          end)
    (String.split_on_char '\n' src);
  finish ();
  let b = Buffer.create 4096 in
  let pr fmt = Printf.bprintf b fmt in
  let old_lines = List.map String.trim (String.split_on_char '\n' old) in
  List.iter (fun t -> if t <> "" && t.[0] = '#' then pr "%s\n" t) old_lines;
  let layouts =
    if !layouts <> [] then List.rev !layouts
    else List.filter (fun t -> List.mem (fst (cut t)) [ "org"; "mapper"; "bank" ]) old_lines in
  List.iter (fun t -> pr "%s\n" t) layouts;
  (* 入口・跳び表・自己書き換えは .asm からは取り出せないので、古い注釈の行をそのまま残す *)
  List.iter (fun t -> if List.mem (fst (cut t)) [ "entry"; "jtbl"; "smc" ] then pr "%s\n" t) old_lines;
  List.iter (fun (a, n) -> pr "file    %s %s\n" (adr a) n) (List.sort_uniq compare !files);
  List.iter (fun (a, n) -> pr "label   %s %s\n" (adr a) n) (List.sort_uniq compare !labels);
  (* 同じ番地のコメントは、書いた順のまま *)
  List.iter (fun (a, c) -> pr "comment %s%s\n" (adr a) (if c = "" then "" else " " ^ c))
    (List.stable_sort (fun (a, _) (b, _) -> compare a b) (List.rev !comments));
  let chunks = List.rev !chunks in
  (* 古い注釈に直接書いた閉じた範囲のうち、.asm の行から取り出した範囲に重ならないものは残す（一部だけ出力したとき） *)
  let covered (bk, lo) hi =
    List.exists (fun c ->
        (bk = None || fst c.lo = bk) && snd c.lo <= hi && lo < c.nxt) chunks in
  let seen_org = Hashtbl.create 1024 in           (* .asm に行がある番地。そこは .asm の内容が正しい *)
  List.iter (fun line -> match find_addr line with Some (_, a, _) -> Hashtbl.replace seen_org a () | None -> ())
    (String.split_on_char '\n' src);
  List.iter (fun t ->
      match words t with
      | "data" :: rng :: _ when is_address rng && String.contains rng '-' ->
        (match String.split_on_char '-' rng with
         | [ lo; hi ] ->
           let lo = loc 0 lo and hi = loc 0 hi in
           if not (covered lo (snd hi)) && not (Hashtbl.mem seen_org lo) then pr "%s\n" t
         | _ -> ())
      | _ -> ()) old_lines;
  List.iter (fun c ->
      let fmt =
        if not c.wide then (if c.text then "text" else "db")
        else match c.pbank with
          | Some k -> Printf.sprintf "ptrbank %d" k
          | None -> if c.ptr then "ptr" else "dw" in
      let default = if c.text then 16 else 8 in
      pr "data    %s-%s %s%s\n" (adr c.lo) (adr (fst c.lo, c.nxt - 1)) fmt
        (if c.rows > 1 || c.most > default then " " ^ string_of_int c.most else ""))
    chunks;
  Buffer.contents b
