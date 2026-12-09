(* 到達可能性の解析（--reach）。入口から制御フロー（call / jp / jr / djnz / 条件分岐の両方向）を辿り、
   各番地を「命令の開始」「命令の途中」「データ（注釈）」「未到達」に分類する。
   線形の逆アセンブルと違い、到達しないバイトは命令として読まないので、データの中のバイト列を
   命令と誤読しない。逆に、間接分岐（jp (hl) など）や計算で求める行き先は辿れないので、
   未解決として報告する。注釈の entry（入口）と jtbl（跳び表）で、辿る手がかりを足せる。
   data の注釈と制御フローの主張が食い違う所（行き先がデータ範囲、命令の途中への分岐など）は、
   競合として一覧にする。どちらが正しいかは決めない。

   --truth で、アセンブラが出した命令開始番地の表（ground truth）を渡すと、分類と突き合わせて
   見落とし（truth にあるのに命令でない）と誤検出（命令なのに truth にない）を数える。 *)

open Asm

let run (t : Ann.t) ?org ?mapper ?(default_org = 0) ?(data = []) ~entries ~truth rom =
  let t : Ann.t = { t with entries = t.entries @ List.map (fun a -> 0, a) entries } in
  let l = Ann.layout t ?org ?mapper ~default_org (String.length rom) in
  let r = Ann.resolve t l ~extra:data in
  let seg_of k = if Ann.banked l then l.Ann.segs.(Ann.bank_of k) else l.Ann.segs.(0) in
  let key_at s p =
    let a = s.Ann.base + p - s.Ann.off in
    if Ann.banked l then Ann.key s.Ann.bank a else a in
  let name_of k = match Hashtbl.find_opt r.Ann.names k with Some n -> " " ^ n | None -> "" in
  (* 分類と主張 *)
  let code = Hashtbl.create 8192 in        (* 開始の key -> 命令の長さ *)
  let mid = Hashtbl.create 8192 in         (* 命令の途中の key *)
  let bad = Hashtbl.create 64 in           (* 到達したが命令として読めない key *)
  let dclaim = Hashtbl.create 8192 in      (* データとして主張された key -> 主張の出どころ *)
  let conflicts = ref [] in
  let conflict fmt = Printf.ksprintf (fun s -> conflicts := s :: !conflicts) fmt in
  let indirect = ref [] in                 (* (出発点の key, 命令) *)
  let unresolved = ref [] in               (* (出発点の key, 行き先の番地)。バンクが決まらない *)
  let outside = Hashtbl.create 256 in     (* ROM の外の行き先の key *)
  (* data の注釈の範囲を、データの主張として広げる *)
  List.iter (fun (lo, hi, _, _) ->
      Array.iter (fun s ->
          let a = max lo s.Ann.off and b = min hi (s.Ann.off + s.Ann.len) in
          for p = a to b - 1 do
            if not (Hashtbl.mem dclaim (key_at s p)) then
              Hashtbl.replace dclaim (key_at s p) "data の注釈"
          done) l.Ann.segs) r.Ann.ranges;
  (* 辿る先の登録。データの主張や命令の途中と食い違えば、辿らずに競合として記録する *)
  let stack = ref [] in
  let add_target from desc k =
    match Ann.pos_of_key l k with
    | None -> Hashtbl.replace outside k ()
    | Some _ ->
      if Hashtbl.mem mid k then
        conflict "%s%s: %s の行き先 %s%s は命令の途中です" (Ann.where from) (name_of from) desc
          (Ann.where k) (name_of k)
      else if Hashtbl.mem dclaim k then
        conflict "%s%s: %s の行き先 %s%s はデータとして注釈されています（%s）"
          (Ann.where from) (name_of from) desc (Ann.where k) (name_of k) (Hashtbl.find dclaim k)
      else stack := k :: !stack in
  let add_jump from desc v =
    match Ann.refer l (seg_of from) v with
    | Some k -> add_target from desc k
    | None -> unresolved := (from, v) :: !unresolved in
  let add_fall from n =
    let s = seg_of from in
    match Ann.pos_of_key l from with
    | Some p when p + n < s.Ann.off + s.Ann.len -> add_target from "続き" (key_at s (p + n))
    | _ -> () in
  (* 跳び表: エントリを辿る先として登録し、表のバイトはデータとして主張する（バイト数 3 は命令の並び） *)
  List.iter (fun (base, size, count) ->
      match Ann.pos_of_key l base with
      | None -> conflict "跳び表 %s は ROM の外です" (Ann.where base)
      | Some bp ->
        let s = seg_of base in
        for i = 0 to count - 1 do
          let ep = bp + i * size in
          if ep + size <= s.Ann.off + s.Ann.len then begin
            if size < 3 then
              for j = 0 to size - 1 do
                Hashtbl.replace dclaim (key_at s (ep + j)) (Printf.sprintf "跳び表 %s" (Ann.where base))
              done;
            (match size with
             | 1 -> add_jump base "跳び表" ((Ann.addr_of base + Char.code rom.[ep]) land 0xffff)
             | 2 -> add_jump base "跳び表" (Char.code rom.[ep] lor (Char.code rom.[ep + 1] lsl 8))
             | _ -> add_target base "跳び表" (key_at s ep))
          end
        done) r.Ann.jtbls;
  (* 入口 *)
  List.iter (fun k ->
      match Ann.pos_of_key l k with
      | None -> conflict "入口 %s は ROM の外です" (Ann.where k)
      | Some _ -> stack := k :: !stack) r.Ann.entries;
  (* 1 命令を読み、分類して、辿る先を積む *)
  let decode k =
    let s = seg_of k in
    let pc = Ann.addr_of k in
    let rd a =
      if a < s.Ann.base || a >= s.Ann.base + s.Ann.len then raise Not_found;
      Char.code rom.[s.Ann.off + (a - s.Ann.base)] in
    try (match Dis.dis rd pc with Ins (op, args), n -> Some (op, args, n) | _ -> None)
    with _ -> None in
  let last_num args = match List.rev args with I (Num v) :: _ -> Some v | _ -> None in
  let rec go () =
    match !stack with
    | [] -> ()
    | k :: rest ->
      stack := rest;
      if not (Hashtbl.mem code k || Hashtbl.mem bad k) then begin
        if Hashtbl.mem mid k then
          conflict "%s%s は命令の途中ですが、辿る先になっています" (Ann.where k) (name_of k)
        else if Hashtbl.mem dclaim k then ()
        else (match decode k with
          | None ->
            Hashtbl.replace bad k ();
            conflict "%s%s は命令として読めません" (Ann.where k) (name_of k)
          | Some (op, args, n) ->
            Hashtbl.replace code k n;
            let s = seg_of k in
            let p = Option.get (Ann.pos_of_key l k) in
            for i = 1 to n - 1 do
              let mk = key_at s (p + i) in
              if Hashtbl.mem code mk then
                conflict "%s%s の命令が %s%s の命令と重なります" (Ann.where k) (name_of k)
                  (Ann.where mk) (name_of mk);
              if Hashtbl.mem dclaim mk then
                conflict "%s%s の命令がデータとして注釈された範囲（%s）と重なります"
                  (Ann.where k) (name_of k) (Hashtbl.find dclaim mk);
              Hashtbl.replace mid mk ()
            done;
            (match op, args with
             | "jp", [ M _ ] -> indirect := (k, (op, args)) :: !indirect
             | "jp", _ ->
               (match last_num args with Some v -> add_jump k "jp" v | None -> ());
               if List.length args > 1 then add_fall k n
             | "jr", _ ->
               (match last_num args with Some v -> add_jump k "jr" v | None -> ());
               if List.length args > 1 then add_fall k n
             | "djnz", _ ->
               (match last_num args with Some v -> add_jump k "djnz" v | None -> ());
               add_fall k n
             | "call", _ ->
               (match last_num args with Some v -> add_jump k "call" v | None -> ());
               add_fall k n
             | "rst", _ ->
               (match last_num args with Some v -> add_jump k "rst" v | None -> ());
               add_fall k n
             | "ret", [] -> ()
             | "ret", _ -> add_fall k n
             | ("reti" | "retn"), _ -> ()
             | _ -> add_fall k n))
      end;
      go ()
  in
  go ();
  (* 未到達の範囲（どの分類にも入らないバイトの連なり） *)
  let unknown = ref [] in
  let unknown_bytes = ref 0 in
  Array.iter (fun s ->
      let p = ref s.Ann.off in
      while !p < s.Ann.off + s.Ann.len do
        let k = key_at s !p in
        if Hashtbl.mem code k || Hashtbl.mem mid k || Hashtbl.mem bad k || Hashtbl.mem dclaim k then incr p
        else begin
          let lo = !p in
          while !p < s.Ann.off + s.Ann.len
                && (let k = key_at s !p in
                    not (Hashtbl.mem code k || Hashtbl.mem mid k || Hashtbl.mem bad k || Hashtbl.mem dclaim k)) do
            incr p
          done;
          unknown_bytes := !unknown_bytes + (!p - lo);
          unknown := (key_at s lo, key_at s (!p - 1), !p - lo) :: !unknown
        end
      done) l.Ann.segs;
  let unknown = List.rev !unknown in
  (* 報告 *)
  let out = ref [] in
  let line fmt = Printf.ksprintf (fun s -> out := s :: !out) fmt in
  let code_bytes = Hashtbl.fold (fun _ n a -> a + n) code 0 in
  line "到達可能性の解析（--reach）: ROM %d バイト、入口 %d 件、跳び表 %d 件"
    (String.length rom) (List.length r.Ann.entries) (List.length r.Ann.jtbls);
  line "命令の開始 %d 件（コード %d バイト）、データ（注釈） %d バイト、命令として読めない到達 %d 件、未到達 %d バイト"
    (Hashtbl.length code) code_bytes (Hashtbl.length dclaim) (Hashtbl.length bad) !unknown_bytes;
  let section title xs =
    line "";
    line "== %s ==" title;
    if xs = [] then line "（なし）" else List.iter (line "%s") xs in
  section "競合・異常" (List.sort_uniq compare !conflicts);
  section "未解決の間接分岐"
    (List.sort compare (List.map (fun (k, ins) -> Printf.sprintf "%s%s: %s（行き先が静的には決まらない）"
                            (Ann.where k) (name_of k) (show_ins ins)) !indirect));
  section "バンクが決まらない行き先"
    (List.sort compare (List.map (fun (k, v) -> Printf.sprintf "%s%s: 0x%04x（いくつものバンクが現れる番地）"
                            (Ann.where k) (name_of k) v) !unresolved));
  section "ROM の外への参照"
    (List.sort compare (Hashtbl.fold (fun k () a -> (Ann.where k ^ name_of k) :: a) outside []));
  section "自己書き換え（注釈）"
    (List.sort compare (Hashtbl.fold (fun k (w, tmpl) a ->
         (Printf.sprintf "%s%s: %s（書き換え元 %s）%s" (Ann.where k) (name_of k) tmpl (Ann.where w)
            (if Hashtbl.mem code k then "" else " ※未到達")) :: a) r.Ann.smcs []));
  section "未到達の範囲"
    (List.mapi (fun i (lo, hi, n) ->
         if i < 100 then Printf.sprintf "%s-%s（%d バイト）" (Ann.where lo) (Ann.where hi) n else "")
       unknown
     |> List.filter (( <> ) "")
     |> fun xs -> if List.length unknown > 100 then xs @ [ Printf.sprintf "ほか %d 件" (List.length unknown - 100) ] else xs);
  (match truth with
   | None -> ()
   | Some addrs ->
     line "";
     line "== ground truth との比較 ==";
     if Ann.banked l then line "バンクのある ROM では番地が一意でないので、比較を省きます"
     else begin
       let tset = Hashtbl.create 8192 in
       List.iter (fun a -> Hashtbl.replace tset a ()) addrs;
       let missed = List.filter (fun a -> not (Hashtbl.mem code a)) addrs in
       let extra = Hashtbl.fold (fun k _ a -> if Hashtbl.mem tset k then a else k :: a) code [] in
       line "truth の命令開始 %d 件のうち、見落とし %d 件、誤検出 %d 件"
         (List.length addrs) (List.length missed) (List.length extra);
       List.iter (fun a -> line "見落とし %04x" a) (List.sort compare missed |> List.filteri (fun i _ -> i < 50));
       List.iter (fun k -> line "誤検出 %s%s" (Ann.where k) (name_of k))
         (List.sort compare extra |> List.filteri (fun i _ -> i < 50))
     end);
  List.rev !out
