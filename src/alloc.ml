(* 置き場所の割り当て。変数をどのレジスタ（またはメモリ）に置くかを、実際にコードを出して
   測りながら決める。関数の引数の置き場所も同じ仕組みで決まるので、呼び出し規約は関数ごとに変わる。

   進め方:
   0. 全部メモリに置く。これは必ずコードが出せる。
   1. 受け渡しのある変数どうし（継続の引数と渡す値、演算の結果と元の値）を同じ置き場所にまとめてみる。
      コストが悪くならなければ採用。受け渡しの命令が消える。
   2. まとまりごとに、各レジスタへ置いてみる。いちばん安くなる置き場所を採用。重い変数から順に。
   コードが出せない割り当て（Gen.Stuck）は単に不採用になる。 *)

open Ir
open Asm
module L = Live

(* ---- 仕上げの置き換え ---- *)

let neg = function "z" -> "nz" | "nz" -> "z" | "c" -> "nc" | "nc" -> "c" | c -> c

(* 行には (行, 重み) の形で、何回実行されそうかの重みが付いている *)

let rec next_label l = function
  | (Label l', _) :: rest -> l = l' || next_label l rest
  | (Rem _, _) :: rest -> next_label l rest
  | _ -> false

let rec first = function                     (* ラベルやコメントを飛ばした最初の命令 *)
  | ((Label _ | Rem _), _) :: rest -> first rest
  | (Ins i, _) :: _ -> Some i
  | _ -> None

let rec refs_e acc = function
  | Sym s -> s :: acc
  | Add (x, y) -> refs_e (refs_e acc x) y
  | Lo x | Hi x | Uop (_, x) -> refs_e acc x
  | Bop (_, x, y) -> refs_e (refs_e acc x) y
  | Here -> acc
  | Num _ -> acc

let rec refs_arg acc = function I e | X (_, e) -> refs_e acc e | M x -> refs_arg acc x | R _ -> acc

let refs code =
  List.fold_left (fun acc (l, _) -> match l with Ins (_, args) -> List.fold_left refs_arg acc args | _ -> acc) [] code

(* 飛び先がすぐ ret や別のジャンプなら、そこを経由しない *)
let thread code =
  let at = Hashtbl.create 16 in
  let rec scan = function
    | (Label l, _) :: rest -> Hashtbl.replace at l (first rest); scan rest
    | _ :: rest -> scan rest
    | [] -> ()
  in
  scan code;
  let target l = Option.join (Hashtbl.find_opt at l) in
  List.map
    (fun (line, d) ->
      ( (match line with
         | Ins ("jp", [ I (Sym l) ]) ->
           (match target l with
            | Some ("ret", []) -> Ins ("ret", [])
            | Some ("jp", [ I t ]) -> Ins ("jp", [ I t ])
            | _ -> line)
         | Ins ("jp", [ R cc; I (Sym l) ]) ->
           (match target l with
            | Some ("ret", []) -> Ins ("ret", [ R cc ])
            | Some ("jp", [ I t ]) -> Ins ("jp", [ R cc; I t ])
            | _ -> line)
         | _ -> line),
        d ))
    code

let rec rewrite = function
  (* すぐ次の行へのジャンプは要らない *)
  | (Ins ("jp", [ I (Sym l) ]), _) :: rest when next_label l rest -> rewrite rest
  (* 条件付きで 1 つ飛び越すジャンプは、条件を逆にして 1 つにする *)
  | (Ins ("jp", [ R cc; I (Sym l) ]), d) :: (Ins ("jp", [ I t ]), _) :: rest when next_label l rest ->
    rewrite ((Ins ("jp", [ R (neg cc); I t ]), d) :: rest)
  | (Ins ("jp", [ R cc; I (Sym l) ]), d) :: (Ins ("ret", []), _) :: rest when next_label l rest ->
    rewrite ((Ins ("ret", [ R (neg cc) ]), d) :: rest)
  (* 呼んですぐ戻るなら、飛ぶだけでよい *)
  | (Ins ("call", x), d) :: (Ins ("ret", []), _) :: rest -> (Ins ("jp", x), d) :: rewrite rest
  | x :: rest -> x :: rewrite rest
  | [] -> []

(* 無条件に飛んだ後、誰も飛んでこない所までは実行されない *)
let dead keep code =
  let live = Hashtbl.create 32 in
  List.iter (fun l -> Hashtbl.replace live l ()) (keep @ refs code);
  let rec go skip = function
    | [] -> []
    | (Rem _, _) :: ((Label l, _) :: _ as rest) when skip && not (Hashtbl.mem live l) -> go true rest
    | ((Rem _, _) as r) :: ((Label _, _) :: _ as rest) -> r :: go false rest
    | ((Label l, _) as x) :: rest -> if skip && not (Hashtbl.mem live l) then go true rest else x :: go false rest
    | x :: rest when skip -> ignore x; go true rest
    | ((Ins (("jp" | "ret"), ([] | [ I _ ] | [ M _ ])), _) as x) :: rest -> x :: go true rest
    | x :: rest -> x :: go false rest
  in
  go false code

(* 1 回の置き換えが次の置き換えを可能にすることがあるので、2 回かける *)
(* 命令が読むレジスタ。分からない命令や、飛ぶ・呼ぶ・戻る命令は None（その先で何が読まれるか分からない） *)
let reads (op, args) =
  let rec regs = function R r -> halves r | M x -> regs x | X (r, _) -> [ r ] | I _ -> [] in
  let all l = List.concat_map regs l in
  match op, args with
  | "ld", R _ :: rest -> Some (all rest)
  | "ld", d :: rest -> Some (regs d @ all rest)
  | ("inc" | "dec"), _ -> Some (all args)
  | ("add" | "adc" | "sbc"), _ -> Some (all args)
  | ("sub" | "and" | "or" | "xor" | "cp"), _ -> Some ("a" :: all args)
  | ("rl" | "rr" | "rlc" | "rrc" | "sla" | "sra" | "srl" | "bit" | "res" | "set" | "out"), _ -> Some (all args)
  | "in", R _ :: rest -> Some (all rest)
  | "push", [ R "af" ] -> Some [ "a" ]
  | "push", _ -> Some (all args)
  | "pop", _ -> Some []
  | ("cpl" | "neg" | "daa" | "rlca" | "rrca" | "rla" | "rra"), _ -> Some [ "a" ]
  | ("di" | "ei" | "nop" | "scf" | "ccf"), _ -> Some []
  | _ -> None

(* 読まれる前に上書きされる 8bit レジスタへの ld を消す。ラベル、飛ぶ・呼ぶ・戻る命令に当たったら、
   生きているとみなす。ld はフラグを変えないので、消しても困らない。
   16bit の inc / dec（フラグを変えない）も、結果が読まれないなら消す。16bit の読み書きの後に、
   HL を元へ戻す dec hl がよく残る。
   ld r,a のすぐ後の ld a,r（と、その逆）は、同じ値を写し戻すだけなので消す。
   この 2 つ（fine）は、割り当てが決まった後のコードにだけかける。探索の値段に入れると、値段の小さな違いで
   貪欲な探索が別の割り当てに落ち、かえって遅くなった（damaxian 02 の BulletMove）。消すだけなので、
   最後にかければ、元より遅くなることはない。 *)
let dead_ld ~fine code =
  let rec live r = function
    | (Rem _, _) :: rest -> live r rest
    | (Ins i, _) :: rest ->
      (match reads i with
       | None -> true
       | Some rd -> List.mem r rd || ((not (List.mem r (writes i))) && live r rest))
    | _ -> true
  in
  let rec go = function
    | (Ins ("ld", [ R r; _ ]), _) :: rest when List.mem r all8 && not (live r rest) -> go rest
    | (Ins (("inc" | "dec"), [ R (("hl" | "de" | "bc") as r) ]), _) :: rest
      when fine && not (List.exists (fun h -> live h rest) (halves r)) -> go rest
    | ((Ins ("ld", [ R x; R y ]), _) as i) :: (Ins ("ld", [ R y'; R x' ]), _) :: rest
      when fine && x = y' && y = x' && List.mem x all8 && List.mem y all8 -> go (i :: rest)
    (* ld d,h; ld e,l; ld (nn),de は、HL から直に ld (nn),hl として、写しを後ろへ回す（要らなければ上で消える） *)
    | ((Ins ("ld", [ R hi; R "h" ]), _) as i1) :: ((Ins ("ld", [ R lo; R "l" ]), _) as i2) :: (Ins ("ld", [ (M (I _) as m); R p ]), d) :: rest
      when fine && List.mem p [ "de"; "bc" ] && halves p = [ hi; lo ] ->
      go ((Ins ("ld", [ m; R "hl" ]), d) :: i1 :: i2 :: rest)
    | x :: rest -> x :: go rest
    | [] -> []
  in
  go code

let tidy ?(fine = false) ?(wrap = fun c -> c) keep code =
  let once code = dead keep (rewrite (thread (dead_ld ~fine code))) in
  Cost.short (wrap (once (once code)))

(* 関数の壊すレジスタ: 自分が書くものと、呼んだ先が壊すもの *)
let clobs ~info ~exts code =
  List.sort_uniq compare
    (List.concat_map
       (fun (line, _) ->
         match line with
         | Ins (("call" | "jp"), [ I (Sym g) ]) when Hashtbl.mem info g -> (Hashtbl.find info g : Gen.info).clob
         | Ins (("call" | "jp"), [ I (Sym g) ]) when List.mem_assoc g exts -> (let _, _, _, c = List.assoc g exts in c)
         | Ins (("call" | "jp"), [ I (Num n) ]) ->
           (match List.find_opt (fun (_, (_, _, addr, _)) -> addr = n) exts with
            | Some (_, (_, _, _, clob)) -> clob
            | None -> all8)
         | Ins ("call", _) -> all8
         | Ins i -> writes i
         | _ -> [])
       code)

(* clobbers(...) と書いた関数が壊してよいレジスタ。戻り値のレジスタは、書かなくても壊してよい *)
let allowed (f : Ir.fn) =
  Option.map (fun ok -> ok @ (match f.ret with Some U8 -> [ "a" ] | Some U16 -> [ "h"; "l" ] | None -> [])) f.clobbers

let pair_of = function "a" -> "af" | "b" | "c" -> "bc" | "d" | "e" -> "de" | "h" | "l" -> "hl" | r -> r

(* clobbers(...) の約束を守る。約束にないのに壊すレジスタの組を、入口で push し、出口で pop する。
     ret           ->  pop ...; ret
     ret cc        ->  jp cc,f.out（f.out: pop ...; ret）
     jp g（末尾呼び出し）  ->  call g; pop ...; ret
   自分の入口へ戻るループは、push の後（f.in）へ飛ぶ。割り当ての値段にこの分が入るので、探索は
   約束にないレジスタを、なるべく使わないように選ぶ。 *)
let keep (f : Ir.fn) ~info ~exts code =
  match allowed f with
  | None -> code
  | Some ok ->
    let bad = List.filter (fun r -> not (List.mem r ok)) (clobs ~info ~exts code) in
    let order = List.filter (fun q -> List.exists (fun r -> pair_of r = q) bad) [ "af"; "bc"; "de"; "hl"; "ix"; "iy" ] in
    if order = [] then code
    else begin
      let local = Hashtbl.create 32 in
      List.iter (function Label l, _ -> Hashtbl.replace local l () | _ -> ()) code;
      let entry = f.name ^ ".in" and out = f.name ^ ".out" in
      let pops w = List.rev_map (fun q -> Ins ("pop", [ R q ]), w) order @ [ Ins ("ret", []), w ] in
      let wout = ref 0. in
      let rec go = function
        | (Label l, w) :: rest when l = f.name ->
          ((Label l, w) :: List.map (fun q -> Ins ("push", [ R q ]), w) order) @ ((Label entry, w) :: go rest)
        | (Ins ("ret", []), w) :: rest -> pops w @ go rest
        | (Ins ("ret", [ R cc ]), w) :: rest -> wout := !wout +. w; (Ins ("jp", [ R cc; I (Sym out) ]), w) :: go rest
        | (Ins ("jp", [ I ((Sym _ | Num _) as g) ]), w) :: rest when (match g with Sym l -> not (Hashtbl.mem local l) | _ -> true) ->
          ((Ins ("call", [ I g ]), w) :: pops w) @ go rest
        | (Ins (op, args), w) :: rest ->
          (Ins (op, List.map (function I (Sym l) when l = f.name -> I (Sym entry) | a -> a) args), w) :: go rest
        | x :: rest -> x :: go rest
        | [] -> []
      in
      let body = go code in
      if !wout > 0. then body @ ((Label out, !wout) :: pops !wout) else body
    end

(* 壊すレジスタを、clobbers(...) の書き方で（組がそろっていれば bc などとまとめる） *)
let show_clob rs =
  let has r = List.mem r rs in
  let pairs = List.filter (fun q -> List.for_all has (halves q)) [ "bc"; "de"; "hl" ] in
  let rest = List.filter (fun r -> not (List.exists (fun q -> List.mem r (halves q)) pairs)) rs in
  "clobbers(" ^ String.concat ", " (List.filter has [ "a" ] @ pairs @ List.filter (fun r -> r <> "a") rest) ^ ")"

(* ---- 関数 1 つの割り当て ---- *)

let trials = ref 0 and stuck = ref 0             (* 試した回数と、行き詰まった回数 *)
(* 関数 1 つで試す回数の上限。1 回の手間は関数の大きさに比例するので、大きい関数ほど回数を減らす。 *)
let budget nvars = max 200 (min 1500 (150_000 / max 1 nvars))
let regs8 = [ "a"; "b"; "c"; "d"; "e"; "h"; "l" ]
let regs16 = [ "hl"; "de"; "bc" ]

(* 呼ぶ側で引数を置き場所へ移す時間（T）の見積もり。src は呼ぶ側での値の場所（レジスタ名、"#" 定数、"@" メモリ）、
   dst は引数の置き場所（"@" で始まればメモリ）。 *)
let move_t src dst wide =
  let mem h = String.length h > 0 && h.[0] = '@' in
  let x h = h = "ix" || h = "iy" in
  if src = dst && not (mem src) then 0
  else if wide then
    match src with
    | "#" -> if mem dst then 26 else if x dst then 14 else 10
    | "@" -> if mem dst then 32 else if dst = "hl" then 16 else 20
    | _ when mem dst -> if src = "hl" then 16 else 20
    | _ when x src || x dst -> 25                   (* push / pop *)
    | _ -> 8
  else
    match src with
    | "#" -> if mem dst then 20 else 7
    | "@" -> if mem dst then 26 else if dst = "a" then 13 else 17
    | _ when mem dst -> if src = "a" then 13 else 17
    | _ -> 4

(* 関数の値段の合計（呼び出し規約を決め直した方を採るかどうかに使う）と、1 回目の関数ごとの値段 *)
let total = ref 0.
let first_price : (string, int) Hashtbl.t = Hashtbl.create 64
let first_res = Hashtbl.create 64

(* 割り当てを探す。戻り値は (コード, 表, 引数の置き場所, 候補の番地, 値段)。
   hint n h: n 番目の引数を h に置いたとき、呼ぶ側で値を移す手間（値段の単位） *)
let solve ?(hint = fun _ _ -> 0.) ~opt ~info ~exts (f : Ir.fn) body vars =
  let cls = Hashtbl.create 64 in                       (* 変数 -> まとまりの代表 *)
  let chome = Hashtbl.create 64 in                     (* 代表 -> 置き場所。"" はメモリ *)
  List.iter (fun (x, _, _) -> Hashtbl.replace cls x x; Hashtbl.replace chome x "") vars;
  let home x =
    let r = Hashtbl.find cls x in
    match Hashtbl.find chome r with "" -> "@" ^ f.name ^ "." ^ r | h -> h
  in
  let gen ?fine () =
    let code, data = Gen.fn ~info ~exts ~home ~pick:opt f body in
    (* 表から参照される飛び先は、消してはいけない *)
    let labels = List.concat_map (function Db es -> List.fold_left refs_e [] es | _ -> []) data in
    tidy ?fine ~wrap:(keep f ~info ~exts) (f.name :: (f.name ^ ".done") :: labels) code, data
  in
  (* 引数の置き場所には、呼ぶ側で値を移す手間を足す（2 回目だけ。hint） *)
  let price (code, data) =
    let moves = List.mapi (fun n (p, _) -> if Hashtbl.mem cls p then hint n (home p) else 0.) f.ps in
    Cost.price code data + int_of_float (List.fold_left ( +. ) 0. moves)
  in
  (* 試せる回数には上限を付ける。大きな関数で時間が膨らまないように。
     重い変数から順に試すので、上限に達しても大事な変数は済んでいる。 *)
  let left = ref (budget (List.length vars)) in
  let try_ () =
    incr trials;
    decr left;
    match gen () with
    | r -> Some (price r)
    | exception Gen.Stuck why ->
      incr stuck;
      (* HL_WHY=変数名 を付けると、その変数の置き場所を試して行き詰まった理由を出す *)
      (match Sys.getenv_opt "HL_WHY" with
       | Some v when Hashtbl.mem cls v && not (Gen.is_mem (home v)) ->
         Printf.eprintf "%s を %s に置けない: %s\n" v (home v) why
       | _ -> ());
      None
  in
  let best = ref (price (gen ())) in
  if opt then begin
    let ty x = let _, t, _ = List.find (fun (y, _, _) -> y = x) vars in t in
    List.iter
      (fun (x, y) ->
        let cx = Hashtbl.find cls x and cy = Hashtbl.find cls y in
        if !left > 0 && cx <> cy && ty x = ty y then begin
          let moved = List.filter (fun (v, _, _) -> Hashtbl.find cls v = cy) vars in
          let set c = List.iter (fun (v, _, _) -> Hashtbl.replace cls v c) moved in
          set cx;
          match try_ () with Some c when c <= !best -> best := c | _ -> set cy
        end)
      (L.pairs f);
    (* まとまりの重さ（中の変数の重さの合計）の順に並べる。重いものから良い場所を取る。 *)
    let weight = Hashtbl.create 64 in
    List.iter
      (fun (x, _, n) ->
        let r = Hashtbl.find cls x in
        Hashtbl.replace weight r (n + Option.value ~default:0 (Hashtbl.find_opt weight r)))
      vars;
    let reps =
      List.stable_sort
        (fun (x, _, _) (y, _, _) -> compare (Hashtbl.find weight y) (Hashtbl.find weight x))
        (List.filter (fun (x, _, _) -> Hashtbl.find cls x = x) vars)
    in
    (* 何周かする。周りの置き場所が決まった後で、もっと良い場所が見つかることがある
       （A に置く値が決まって初めて、ポインタを HL に置ける、など）。良くならなかった周で終わり。 *)
    let round reps =
      let was = !best in
      List.iter
        (fun (x, t, _) ->
          if Hashtbl.find cls x = x then begin
            (* clobbers(...) と書いた関数の引数は、書いたレジスタにだけ置く。呼ぶ側が引数を入れるレジスタも、
               呼べば変わるレジスタだから *)
            let ok_home h =
              match allowed f with
              | Some ok when List.exists (fun (p, _) -> Hashtbl.find cls p = x) f.ps -> List.for_all (fun r -> List.mem r ok) (halves h)
              | _ -> true
            in
            let cur = Hashtbl.find chome x in
            let pick = ref (cur, []) in
            (* h にいる同じ型のまとまり。x を h へ動かすとき、x の元の場所へ押し出してみる（入れ替え） *)
            let there h =
              if h = "" then []
              else List.filter_map (fun (y, ty, _) ->
                  if y <> x && ty = t && Hashtbl.find cls y = y && Hashtbl.find chome y = h then Some y else None) vars
            in
            let set h ys = Hashtbl.replace chome x h; List.iter (fun y -> Hashtbl.replace chome y cur) ys in
            let unset h ys = Hashtbl.replace chome x cur; List.iter (fun y -> Hashtbl.replace chome y h) ys in
            List.iter
              (fun h ->
                if h <> cur && !left > 0 then begin
                  let trial ys =
                    set h ys;
                    (match try_ () with Some c when c < !best -> best := c; pick := (h, ys) | _ -> ());
                    unset h ys
                  in
                  trial [];
                  let ys = there h in
                  if ys <> [] && !left > 0 then trial ys
                end)
              (List.filter ok_home
                 (if t = U8 then regs8
                  else if Option.map (Hashtbl.find cls) f.self = Some x then [ "hl"; "ix"; "de"; "bc" ]
                  else regs16 @ [ "ix"; "iy" ])
               @ [ "" ]);
            let h, ys = !pick in
            set h ys
          end)
        reps;
      !best < was
    in
    let rec rounds reps n = if n > 0 && round reps && n > 1 then rounds reps (n - 1) in
    let run reps = ignore (round reps); rounds reps 4 in
    (* 並べ方を変えて、もう一度初めから探し、安いほうを採る。1 つずつ動かす探索は、いくつかを同時に
       動かさないと良くならない所で止まる（damaxian の BulletMove: B, C の 16bit 値を DE へ、D, E の 8bit 値を
       B, C へ）。8bit のまとまりを先に決めると、そこへ入りやすい。 *)
    let start = Hashtbl.copy chome and was = !best in
    run reps;
    let first = Hashtbl.copy chome and fbest = !best in
    let restore t = Hashtbl.reset chome; Hashtbl.iter (Hashtbl.replace chome) t in
    restore start;
    best := was;
    left := budget (List.length vars);
    run (List.filter (fun (_, t, _) -> t = U8) reps @ List.filter (fun (_, t, _) -> t <> U8) reps);
    if !best >= fbest then (restore first; best := fbest)
  end;
  Gen.recording := opt;
  let code, data = Fun.protect ~finally:(fun () -> Gen.recording := false) (fun () -> gen ~fine:opt ()) in
  (* メモリ上の置き場所の候補。実際に使われたものだけ、後で番地を割り当てる。 *)
  let slots =
    List.filter_map
      (fun (x, t, _) ->
        let h = home x in
        if Gen.is_mem h && Hashtbl.find cls x = x then Some (String.sub h 1 (String.length h - 1), t) else None)
      vars
  in
  code, data, List.map (fun (p, _) -> home p) f.ps, slots, Cost.price code data

(* プールのタスクを動かすルーチン。n 個のフレームが size バイトおきに並ぶ。
   フレームは「続きの番地 2 バイト、変数」。番地の上位が 0 なら空き。 *)
let pool_code t n size =
  let l s = t ^ "." ^ s and i n = I (Num n) and hl = R "hl" and de = R "de" and a = R "a" in
  let ins op args = Ins (op, args) in
  let scan = [ ins "ld" [ hl; I (Add (Sym (l "pool"), Num 1)) ]; ins "ld" [ de; i size ] ] in
  [ l "resume", [                             (* resume: 全部の個体を、次の yield まで進める *)
      Label (l "resume"); ins "ld" [ hl; I (Sym (l "pool")) ]; ins "ld" [ R "b"; i n ];
      Label (l "each"); ins "push" [ R "bc" ]; ins "push" [ hl ]; ins "call" [ I (Sym (l "go")) ];
      ins "pop" [ hl ]; ins "pop" [ R "bc" ]; ins "ld" [ de; i size ]; ins "add" [ hl; de ];
      ins "djnz" [ I (Sym (l "each")) ]; ins "ret" [];
      Label (l "go");                         (* 続きの番地を読み、HL をフレームの変数に向けて、そこへ飛ぶ *)
      ins "ld" [ R "e"; M hl ]; ins "inc" [ hl ]; ins "ld" [ R "d"; M hl ]; ins "inc" [ hl ];
      ins "ld" [ a; R "d" ]; ins "or" [ a ]; ins "ret" [ R "z" ]; ins "push" [ de ]; ins "ret" [] ];
    l "spawn", [                              (* spawn: 空きを探して最初から始める状態にし、HL で変数の場所を返す *)
      Label (l "spawn") ] @ scan @ [ ins "ld" [ R "b"; i n ];
      Label (l "find"); ins "ld" [ a; M hl ]; ins "or" [ a ]; ins "jr" [ R "z"; I (Sym (l "take")) ];
      ins "add" [ hl; de ]; ins "djnz" [ I (Sym (l "find")) ];
      ins "inc" [ hl ]; ins "ret" [];         (* 空きがない: 走らせない予備の枠を返す。引数はそこへ捨てられる *)
      Label (l "take"); ins "ld" [ M hl; I (Hi (Sym t)) ]; ins "dec" [ hl ]; ins "ld" [ M hl; I (Lo (Sym t)) ];
      ins "inc" [ hl ]; ins "inc" [ hl ]; ins "ret" [] ];
    l "live", [                               (* running: 動いている個体の数を A で返す *)
      Label (l "live") ] @ scan @ [ ins "ld" [ R "bc"; i (n * 256) ];
      Label (l "count"); ins "ld" [ a; M hl ]; ins "or" [ a ]; ins "jr" [ R "z"; I (Sym (l "skip")) ]; ins "inc" [ R "c" ];
      Label (l "skip"); ins "add" [ hl; de ]; ins "djnz" [ I (Sym (l "count")) ]; ins "ld" [ a; R "c" ]; ins "ret" [] ] ]

(* R800 の掛け算の命令（mulub、muluw）を使うか。hlc / hlcc の -r800 で true *)
let r800 = ref false

(* 掛け算のルーチン。下の divmod に足す。
   .mul8 と .mul16 は積の下の桁だけ（符号があってもなくても同じ）。
   .fmul16 と .sfmul16 は、32 ビットの積を A ビット右へずらした下の 16 ビット（固定小数点の掛け算）。 *)
let muls () =
  let ins op args = Ins (op, args) and r x = R x and to_ l = I (Sym l) in
  let hl = r "hl" and de = r "de" and a = r "a" in
  let z80 = not !r800 in
  [ ".mul8", [ "a"; "e" ], (if z80 then [ "a"; "b"; "d" ] else [ "a"; "h"; "l" ]),
    (if z80 then [                                            (* A * E。上の桁から「2 倍して、桁が 1 なら足す」 *)
      Label ".mul8"; ins "ld" [ r "d"; a ]; ins "xor" [ a ]; ins "ld" [ r "b"; I (Num 8) ];
      Label ".mul8.bit"; ins "add" [ a; a ]; ins "sla" [ r "d" ]; ins "jr" [ r "nc"; to_ ".mul8.next" ]; ins "add" [ a; r "e" ];
      Label ".mul8.next"; ins "djnz" [ to_ ".mul8.bit" ]; ins "ret" [] ]
     else [ Label ".mul8"; ins "mulub" [ a; r "e" ]; ins "ld" [ a; r "l" ]; ins "ret" [] ]);
    ".mul16", [ "hl"; "de" ], (if z80 then [ "a"; "b"; "c"; "d"; "e"; "h"; "l" ] else [ "b"; "c"; "d"; "e"; "h"; "l" ]),
    (if z80 then [                                            (* HL * DE の下 16 ビット *)
      Label ".mul16"; ins "ld" [ r "b"; r "h" ]; ins "ld" [ r "c"; r "l" ]; ins "ld" [ hl; I (Num 0) ]; ins "ld" [ a; I (Num 16) ];
      Label ".mul16.bit"; ins "add" [ hl; hl ]; ins "sla" [ r "e" ]; ins "rl" [ r "d" ]; ins "jr" [ r "nc"; to_ ".mul16.next" ];
      ins "add" [ hl; r "bc" ];
      Label ".mul16.next"; ins "dec" [ a ]; ins "jr" [ r "nz"; to_ ".mul16.bit" ]; ins "ret" [] ]
     else [ Label ".mul16"; ins "ld" [ r "b"; r "d" ]; ins "ld" [ r "c"; r "e" ]; ins "muluw" [ hl; r "bc" ]; ins "ret" [] ]);
    ".umul32", [ "hl"; "de" ], (if z80 then all8 else [ "b"; "c"; "d"; "e"; "h"; "l" ]),
    (if z80 then [                                            (* DE:HL = HL * DE（符号なし） *)
      Label ".umul32"; ins "ld" [ r "b"; r "h" ]; ins "ld" [ r "c"; r "l" ]; ins "ld" [ hl; I (Num 0) ]; ins "ld" [ a; I (Num 16) ];
      Label ".umul32.bit"; ins "add" [ hl; hl ]; ins "rl" [ r "e" ]; ins "rl" [ r "d" ]; ins "jr" [ r "nc"; to_ ".umul32.next" ];
      ins "add" [ hl; r "bc" ]; ins "jr" [ r "nc"; to_ ".umul32.next" ]; ins "inc" [ de ];
      Label ".umul32.next"; ins "dec" [ a ]; ins "jr" [ r "nz"; to_ ".umul32.bit" ]; ins "ret" [] ]
     else [ Label ".umul32"; ins "ld" [ r "b"; r "d" ]; ins "ld" [ r "c"; r "e" ]; ins "muluw" [ hl; r "bc" ]; ins "ret" [] ]);
    ".fmul16", [ "hl"; "de"; "a" ], all8, [
      Label ".fmul16"; ins "push" [ r "af" ]; ins "call" [ to_ ".umul32" ]; ins "pop" [ r "af" ]; ins "jp" [ to_ ".shr32" ] ];
    ".sfmul16", [ "hl"; "de"; "a" ], all8, [                  (* 符号付き: 絶対値どうしで掛けて、2 つの符号が違えば符号を変える *)
      Label ".sfmul16"; ins "push" [ r "af" ]; ins "ld" [ a; r "h" ]; ins "xor" [ r "d" ]; ins "push" [ r "af" ];
      ins "call" [ to_ ".abs16" ]; ins "call" [ to_ ".umul32" ];
      ins "pop" [ r "af" ]; ins "call" [ r "m"; to_ ".neg32" ]; ins "pop" [ r "af" ]; ins "jp" [ to_ ".sar32" ] ];
    ".shr32", [], [ "a"; "d"; "e"; "h"; "l" ], [               (* DE:HL を A ビット右へ（上は 0 が入る）。8 ビットずつ先に送る *)
      Label ".shr32"; ins "cp" [ I (Num 8) ]; ins "jr" [ r "c"; to_ ".shr32.bits" ];
      ins "ld" [ r "l"; r "h" ]; ins "ld" [ r "h"; r "e" ]; ins "ld" [ r "e"; r "d" ]; ins "ld" [ r "d"; I (Num 0) ];
      ins "sub" [ I (Num 8) ]; ins "jr" [ to_ ".shr32" ];
      Label ".shr32.bits"; ins "or" [ a ]; ins "ret" [ r "z" ];
      Label ".shr32.bit"; ins "srl" [ r "d" ]; ins "rr" [ r "e" ]; ins "rr" [ r "h" ]; ins "rr" [ r "l" ];
      ins "dec" [ a ]; ins "jr" [ r "nz"; to_ ".shr32.bit" ]; ins "ret" [] ];
    ".sar32", [], [ "a"; "d"; "e"; "h"; "l" ], [               (* 符号を保って右へ *)
      Label ".sar32"; ins "cp" [ I (Num 8) ]; ins "jr" [ r "c"; to_ ".sar32.bits" ];
      ins "ld" [ r "l"; r "h" ]; ins "ld" [ r "h"; r "e" ]; ins "ld" [ r "e"; r "d" ]; ins "ld" [ r "d"; I (Num 0) ];
      ins "bit" [ I (Num 7); r "e" ]; ins "jr" [ r "z"; to_ ".sar32.pos" ]; ins "dec" [ r "d" ];
      Label ".sar32.pos"; ins "sub" [ I (Num 8) ]; ins "jr" [ to_ ".sar32" ];
      Label ".sar32.bits"; ins "or" [ a ]; ins "ret" [ r "z" ];
      Label ".sar32.bit"; ins "sra" [ r "d" ]; ins "rr" [ r "e" ]; ins "rr" [ r "h" ]; ins "rr" [ r "l" ];
      ins "dec" [ a ]; ins "jr" [ r "nz"; to_ ".sar32.bit" ]; ins "ret" [] ];
    ".neg32", [], [ "a"; "d"; "e"; "h"; "l" ], [               (* DE:HL の符号を変える *)
      Label ".neg32"; ins "xor" [ a ]; ins "sub" [ r "l" ]; ins "ld" [ r "l"; a ];
      ins "ld" [ a; I (Num 0) ]; ins "sbc" [ a; r "h" ]; ins "ld" [ r "h"; a ];
      ins "ld" [ a; I (Num 0) ]; ins "sbc" [ a; r "e" ]; ins "ld" [ r "e"; a ];
      ins "ld" [ a; I (Num 0) ]; ins "sbc" [ a; r "d" ]; ins "ld" [ r "d"; a ]; ins "ret" [] ] ]

(* 割り算と余りのルーチン: (名前, 引数の置き場所, 壊すレジスタ, コード)。使われたものだけ ROM に入る。
   1 ビットずつ、余りを左へ送りながら引けるか試す。0 で割ると商は全ビット 1、余りは割られる数。
   掛け算のルーチン（muls）も、ここに並べる。 *)
let divmod () =
  let ins op args = Ins (op, args) and r x = R x and to_ l = I (Sym l) in
  let hl = r "hl" and de = r "de" and a = r "a" in
  [ ".mod8", [ "a"; "e" ], [ "a"; "b"; "d" ], [               (* A / E。余りが A、商が D *)
      Label ".mod8"; ins "ld" [ r "d"; a ]; ins "xor" [ a ]; ins "ld" [ r "b"; I (Num 8) ];
      Label ".mod8.bit"; ins "sla" [ r "d" ]; ins "rla" []; ins "cp" [ r "e" ]; ins "jr" [ r "c"; to_ ".mod8.next" ];
      ins "sub" [ r "e" ]; ins "inc" [ r "d" ];
      Label ".mod8.next"; ins "djnz" [ to_ ".mod8.bit" ]; ins "ret" [] ];
    ".div8", [ "a"; "e" ], [ "a"; "b"; "d" ], [
      Label ".div8"; ins "call" [ to_ ".mod8" ]; ins "ld" [ a; r "d" ]; ins "ret" [] ];
    ".mod16", [ "hl"; "de" ], [ "a"; "b"; "c"; "h"; "l" ], [    (* HL / DE。余りが HL、商が AC *)
      Label ".mod16"; ins "ld" [ a; r "h" ]; ins "ld" [ r "c"; r "l" ]; ins "ld" [ hl; I (Num 0) ];
      ins "ld" [ r "b"; I (Num 16) ];
      Label ".mod16.bit"; ins "sla" [ r "c" ]; ins "rla" []; ins "adc" [ hl; hl ]; ins "jr" [ r "c"; to_ ".mod16.over" ];
      ins "sbc" [ hl; de ]; ins "jr" [ r "nc"; to_ ".mod16.fits" ]; ins "add" [ hl; de ]; ins "jr" [ to_ ".mod16.next" ];
      Label ".mod16.over"; ins "or" [ a ]; ins "sbc" [ hl; de ];
      Label ".mod16.fits"; ins "inc" [ r "c" ];
      Label ".mod16.next"; ins "djnz" [ to_ ".mod16.bit" ]; ins "ret" [] ];
    ".div16", [ "hl"; "de" ], [ "a"; "b"; "c"; "h"; "l" ], [
      Label ".div16"; ins "call" [ to_ ".mod16" ]; ins "ld" [ r "h"; a ]; ins "ld" [ r "l"; r "c" ]; ins "ret" [] ];
    (* 符号付き: 絶対値どうしで割ってから符号を付ける。商の符号は 2 つの符号の xor、余りの符号は割られる数と同じ *)
    ".fill", [ "hl"; "a"; "bc" ], all8, [                       (* HL から BC バイトを A で埋める（BC は 1 以上） *)
      Label ".fill"; ins "ld" [ M hl; a ]; ins "dec" [ r "bc" ]; ins "ld" [ a; r "b" ]; ins "or" [ r "c" ]; ins "ret" [ r "z" ];
      ins "ld" [ r "d"; r "h" ]; ins "ld" [ r "e"; r "l" ]; ins "inc" [ de ]; ins "ldir" []; ins "ret" [] ];
    ".sdiv8", [ "a"; "e" ], [ "a"; "b"; "c"; "d"; "e" ], [
      Label ".sdiv8"; ins "ld" [ r "d"; a ]; ins "xor" [ r "e" ]; ins "ld" [ r "c"; a ]; ins "ld" [ a; r "d" ];
      ins "call" [ to_ ".abs8" ]; ins "call" [ to_ ".mod8" ]; ins "ld" [ a; r "d" ];
      ins "bit" [ I (Num 7); r "c" ]; ins "ret" [ r "z" ]; ins "neg" []; ins "ret" [] ];
    ".smod8", [ "a"; "e" ], [ "a"; "b"; "c"; "d"; "e" ], [
      Label ".smod8"; ins "ld" [ r "c"; a ]; ins "call" [ to_ ".abs8" ]; ins "call" [ to_ ".mod8" ];
      ins "bit" [ I (Num 7); r "c" ]; ins "ret" [ r "z" ]; ins "neg" []; ins "ret" [] ];
    ".abs8", [], [ "a"; "d"; "e" ], [                           (* A と E を絶対値にする *)
      Label ".abs8"; ins "or" [ a ]; ins "jp" [ r "p"; to_ ".abs8.e" ]; ins "neg" [];
      Label ".abs8.e"; ins "ld" [ r "d"; a ]; ins "ld" [ a; r "e" ]; ins "or" [ a ]; ins "jp" [ r "p"; to_ ".abs8.ok" ];
      ins "neg" []; ins "ld" [ r "e"; a ];
      Label ".abs8.ok"; ins "ld" [ a; r "d" ]; ins "ret" [] ];
    ".sdiv16", [ "hl"; "de" ], all8, [
      Label ".sdiv16"; ins "ld" [ a; r "h" ]; ins "xor" [ r "d" ]; ins "push" [ r "af" ];
      ins "call" [ to_ ".abs16" ]; ins "call" [ to_ ".mod16" ]; ins "ld" [ r "h"; a ]; ins "ld" [ r "l"; r "c" ];
      ins "pop" [ r "af" ]; ins "ret" [ r "p" ]; ins "jp" [ to_ ".neg16" ] ];
    ".smod16", [ "hl"; "de" ], all8, [
      Label ".smod16"; ins "ld" [ a; r "h" ]; ins "or" [ a ]; ins "push" [ r "af" ];
      ins "call" [ to_ ".abs16" ]; ins "call" [ to_ ".mod16" ];
      ins "pop" [ r "af" ]; ins "ret" [ r "p" ]; ins "jp" [ to_ ".neg16" ] ];
    ".abs16", [], all8, [                                       (* HL と DE を絶対値にする *)
      Label ".abs16"; ins "bit" [ I (Num 7); r "h" ]; ins "call" [ r "nz"; to_ ".neg16" ];
      ins "bit" [ I (Num 7); r "d" ]; ins "ret" [ r "z" ];
      ins "xor" [ a ]; ins "sub" [ r "e" ]; ins "ld" [ r "e"; a ]; ins "sbc" [ a; a ]; ins "sub" [ r "d" ];
      ins "ld" [ r "d"; a ]; ins "ret" [] ];
    ".neg16", [], [ "a"; "h"; "l" ], [                          (* HL の符号を変える *)
      Label ".neg16"; ins "xor" [ a ]; ins "sub" [ r "l" ]; ins "ld" [ r "l"; a ]; ins "sbc" [ a; a ]; ins "sub" [ r "h" ];
      ins "ld" [ r "h"; a ]; ins "ret" [] ] ]
  @ muls ()

let fn ?hint ~opt ~info ~exts (f : Ir.fn) =
  let go hint = solve ?hint ~opt ~info ~exts f (L.annotate f) (L.vars f) in
  (* 呼ぶ側の手間を入れて決め直すのは、自分の値段が 1 回目より高くならないときだけ。値段の重みはループを
     8 倍までしか数えないので、何千回も回るループの中の損が、1 回の呼び出しの得より小さく見えることがある
     （bench/vm.hl の run: 引数をメモリから IX へ移すと、ループの中で push ix / pop hl が要る） *)
  let code, data, phome, slots, pr =
    match hint, Hashtbl.find_opt first_price f.name with
    | Some _, Some p1 -> let (_, _, _, _, pr) as r = go hint in if pr > p1 then go None else r
    | Some _, None -> go hint
    | None, _ -> let (_, _, _, _, pr) as r = go None in Hashtbl.replace first_price f.name pr; r
  in
  total := !total +. float pr;
  (* 壊すレジスタ。clobbers(...) と書いてあれば、ほかは中でしまってあるので、書いたものだけ *)
  let clob = clobs ~info ~exts code in
  let clob = match allowed f with Some ok -> List.filter (fun r -> List.mem r ok) clob | None -> clob in
  (* 関数の頭の注釈に、壊すレジスタを書き足す（extern の宣言に、そのまま写せる形） *)
  let code = List.map (function Rem s, w when String.starts_with ~prefix:("fn " ^ f.name ^ "(") s -> Rem (s ^ " " ^ show_clob clob), w | x -> x) code in
  if not f.task || f.self <> None then List.map fst code, data, { Gen.phome; clob }, slots
  else begin
    (* タスク: 続きの番地を置く場所と、そこへ飛ぶ入口を足す *)
    let pc = f.name ^ ".pc" in
    ( List.map fst code
      @ [ Label (f.name ^ ".resume"); Ins ("ld", [ R "hl"; M (I (Sym pc)) ]); Ins ("jp", [ M (R "hl") ]) ],
      data, { Gen.phome; clob }, slots @ [ pc, U16 ] )
  end

(* ---- プログラム全体 ---- *)

(* レポート用: 出した関数ごとの (関数, コードのバイト数, 引数の置き場所, 壊すレジスタ, 時間の上限) と、RAM の割り当て *)
type row = { fn : Ir.fn; bytes : int; homes : string list; clobbers : string list; time : Report.bound }
let report : row list ref = ref []
let ram : (string * int) list ref = ref []

type target = {
  org : int;                     (* プログラムを置く番地 *)
  ram : int;                     (* 変数を置く番地 *)
  head : line list;              (* 先頭に置くもの（ROM ヘッダなど） *)
  exit : line list;              (* main から戻ったあとの処理 *)
  calslt : bool;                 (* extern の BIOS 呼び出しを CALSLT 経由にする（.COM はページ 0 が RAM） *)
}

(* 項が名前で指しているもの: 呼ぶ関数と、番地を使う関数・タスク *)
let rec uses t =
  let syms l = List.filter_map (function S (s, _) -> Some s | _ -> None) l in
  match t with
  | Ir.Call (_, g, args, k) -> (g :: syms (List.map fst args)) @ uses k
  | Ir.Let (_, _, e, k) -> syms (L.atoms_of e) @ uses k
  | Ir.Store (_, a, v, k) -> syms [ a; v ] @ uses k
  | Ir.Out (_, v, k) -> syms [ v ] @ uses k
  | Ir.Yield k -> uses k
  | Ir.LetK (ks, b) -> uses b @ List.concat_map (fun (k : Ir.kont) -> uses k.body) ks
  | Ir.If (_, _, a, b, x, y) -> syms [ a; b ] @ uses x @ uses y
  | Ir.Jump (_, args) -> syms args
  | Ir.Switch (a, _, _) -> syms [ a ]
  | Ir.Ret r -> syms (List.map fst (Option.to_list r))

(* .COM ではページ 0 が RAM なので、BIOS の番地を直接呼ぶとゼロページのデータを実行してしまう。
   extern の番地（0x8000 未満。ただし RAM 側を直接呼ぶ 0 番地＝DOS 復帰、0x0005＝BDOS、
   0x001c＝CALSLT、0x0030＝CALLF は除く）への call / jp を、CALSLT（0x001c）経由の
   スタブへの呼び出しに替える。スタブは CALSLT が使う IX と IY を退避する。
   レジスタの受け渡しは CALSLT の約束どおり、呼ばれたルーチンのまま返る。
   スロットを切り替える呼び出しは割り込みの状態が当てにならない（禁止のまま戻る）ので、di してから呼び、戻ったら ei する。 *)
let calslt_wrap exts code =
  let direct = [ 0x0000; 0x0005; 0x001c; 0x0030 ] in
  let stub_of = Hashtbl.create 8 in
  List.iter
    (fun (name, (_, _, addr, _)) ->
      if addr >= 0 && addr < 0x8000 && not (List.mem addr direct) && not (Hashtbl.mem stub_of addr) then
        Hashtbl.replace stub_of addr (name ^ ".calslt"))
    exts;
  let used = Hashtbl.create 8 in
  let rw = function
    | Ins ((("call" | "jp") as op), [ I (Num n) ]) when Hashtbl.mem stub_of n ->
      Hashtbl.replace used n (); Ins (op, [ I (Sym (Hashtbl.find stub_of n)) ])
    | l -> l
  in
  let code = List.map rw code in
  let stub addr label =
    [ Label label;
      Ins ("push", [ R "ix" ]); Ins ("push", [ R "iy" ]);
      Ins ("ld", [ R "ix"; I (Num addr) ]);
      Ins ("ld", [ R "iy"; M (I (Num 0xfcc0)) ]);   (* EXPTBL の 1 バイト前を読むと、主 ROM のスロット番号が IY の上位バイトに入る *)
      Ins ("di", []);
      Ins ("call", [ I (Num 0x001c) ]);
      Ins ("ei", []);
      Ins ("pop", [ R "iy" ]); Ins ("pop", [ R "ix" ]);
      Ins ("ret", []) ]
  in
  let stubs =
    Hashtbl.fold (fun addr label acc -> if Hashtbl.mem used addr then stub addr label @ acc else acc) stub_of []
  in
  code @ stubs

let program1 ?hint ~opt (tg : target) (p : Check.prog) (fns : Ir.fn list) : line list =
  let divmod = divmod () in
  let info = Hashtbl.create 16 in
  let code = ref [] and slots = ref [] and tables = ref [] in
  (* 呼ばれる側から先に決める。呼ぶ側は、相手の引数の置き場所と壊すレジスタを見て決められる。 *)
  (* main からたどれる関数だけを出す。使わないライブラリの関数は ROM に入らない。 *)
  let find g =
    List.find_opt (fun (h : Ir.fn) -> List.exists (fun s -> h.name ^ s = g) [ ""; ".resume"; ".spawn"; ".live"; ".pool"; ".pc"; ".done" ]) fns
  in
  List.iter (fun (l, phome, clob, _) -> Hashtbl.replace info l { Gen.phome; clob }) divmod;
  let times = Hashtbl.create 16 in
  report := [];
  let tasks = ref [] and seen = Hashtbl.create 16 and extra = ref [] and frames = ref [] in
  (* 呼ぶ先の時間の上限。割り算のルーチンは、初めて聞かれたときに測る *)
  let rec callee g =
    match Hashtbl.find_opt times g, List.find_opt (fun (l, _, _, _) -> l = g) divmod with
    | Some b, _ -> b
    | None, Some (_, _, _, lines) ->
      let b = Report.bound lines [] callee [ g ] in
      Hashtbl.replace times g b;
      b
    | None, None -> Report.Unknown
  in
  let rec visit (f : Ir.fn) =
    if not (Hashtbl.mem seen f.name) then begin
      Hashtbl.replace seen f.name ();
      if f.task then begin
        (* resume は何を壊すか分からない。本体より先に登録しておく（本体から自分を spawn できる） *)
        let all = { Gen.phome = []; clob = "ix" :: "iy" :: all8 } in
        List.iter (fun s -> Hashtbl.replace info (f.name ^ s) all) [ ""; ".resume"; ".spawn"; ".live" ];
        match List.find_opt (fun (t, _, _) -> t = f.name) p.pools with
        | Some (t, n, size) ->
          extra := !extra @ pool_code t n size;
          frames := (t ^ ".pool", (n + 1) * size) :: !frames        (* 最後の 1 つは予備の枠 *)
        | None -> tasks := f.name :: !tasks
      end;
      List.iter (fun g -> Option.iter visit (find g)) (uses f.body);
      (* 2 回目: 1 回目に選んだ引数の置き場所が、どれも呼ぶ側の手間がいちばん小さい所で、呼ぶ相手の規約も
         1 回目と同じなら、1 回目の結果をそのまま使う *)
      let deps = List.map (fun g -> g, Hashtbl.find_opt info g) (uses f.body) in
      let settled h (i1 : Gen.info) =
        let best n ph = List.for_all (fun c -> h f.name n c >= h f.name n ph) (regs8 @ regs16 @ [ "ix"; "iy"; "@" ]) in
        List.for_all Fun.id (List.mapi best i1.phome)
      in
      let c, d, i, s =
        match hint, Hashtbl.find_opt first_res f.name with
        | Some h, Some (deps1, ((_, _, i1, _) as r), pr) when deps1 = deps && settled h i1 -> total := !total +. float pr; r
        | _ ->
          let r = fn ?hint:(Option.map (fun h -> h f.name) hint) ~opt ~info ~exts:p.exts f in
          if hint = None then Hashtbl.replace first_res f.name (deps, r, Hashtbl.find first_price f.name);
          r
      in
      Hashtbl.replace info f.name i;
      (* タスクは、入口と、中断から再開する場所のそれぞれから測る *)
      let starts =
        f.name :: List.filter_map (function Label l when f.task && String.starts_with ~prefix:(f.name ^ ".resume") l
                                                         && l <> f.name ^ ".resume" -> Some l | _ -> None) c
      in
      let time = Report.bound c d callee starts in
      Hashtbl.replace times f.name time;
      (* resume の時間: 1 個だけのタスクは「続きへ飛ぶ」分を足す。プールは、個体を順に回る手間と、個体の数 × 本体 *)
      let plus k = function
        | Report.Known (t, e), Report.Known (u, e') -> Report.Known (t + (k * u), e || e')
        | _ -> Report.Unknown
      in
      if f.task then begin
        match List.find_opt (fun (t, _, _) -> t = f.name) p.pools with
        | Some (t, n, size) ->
          List.iter
            (fun (l, lines) ->
              let b = Report.bound lines [] callee [ l ] in
              Hashtbl.replace times l (if l = t ^ ".resume" then plus n (b, time) else b))
            (pool_code t n size)
        | None ->
          let t i = snd (fst (Cost.measure i)) in
          let jump = t ("ld", [ R "hl"; M (I (Num 0)) ]) + t ("jp", [ M (R "hl") ]) in
          Hashtbl.replace times (f.name ^ ".resume") (plus 1 (Report.Known (jump, false), time))
      end;
      let bytes = List.fold_left (fun n l -> match l with Ins x -> n + snd (Cost.measure x) | _ -> n) 0 c in
      report := !report @ [ { fn = f; bytes; homes = i.phome; clobbers = i.clob; time } ];
      code := !code @ c;
      tables := !tables @ d;
      slots := !slots @ s
    end
  in
  visit (Option.get (find "main"));
  (* アセンブラで書いた関数。中から名前で呼ぶ関数（C の関数など）も出す *)
  let rec syms_e acc = function
    | Sym s -> s :: acc
    | Add (x, y) | Bop (_, x, y) -> syms_e (syms_e acc x) y
    | Lo x | Hi x | Uop (_, x) -> syms_e acc x
    | Num _ | Here -> acc
  in
  let rec syms_a acc = function I e | X (_, e) -> syms_e acc e | M x -> syms_a acc x | R _ -> acc in
  List.iter
    (fun (name, lines) ->
      code := !code @ (Rem ("asm " ^ name) :: Label name :: lines);
      List.iter
        (function Ins (_, args) -> List.iter (fun g -> Option.iter visit (find g)) (List.fold_left syms_a [] args) | _ -> ())
        lines)
    p.asms;
  (* コードに名前が出てくる置き場所だけ残す *)
  let used = Hashtbl.create 64 in
  let rec syms = function
    | Sym s -> Hashtbl.replace used s ()
    | Add (x, y) -> syms x; syms y
    | Lo x | Hi x | Uop (_, x) -> syms x
    | Bop (_, x, y) -> syms x; syms y
    | Here -> ()
    | Num _ -> ()
  in
  let rec arg = function I e -> syms e | M x -> arg x | X (_, e) -> syms e | R _ -> () in
  List.iter (function Ins (_, args) -> List.iter arg args | _ -> ()) !code;
  (* プールのルーチンは、呼ばれているものだけ足す *)
  code := !code @ List.concat_map (fun (l, lines) -> if Hashtbl.mem used l then lines else []) !extra;
  (* 割り算のルーチン。使われたものと、それが呼ぶもの（div は mod を呼ぶ）だけ足す *)
  let rec grow () =
    let n = Hashtbl.length used in
    List.iter
      (fun (l, _, _, lines) ->
        if Hashtbl.mem used l then List.iter (function Ins (_, args) -> List.iter arg args | _ -> ()) lines)
      divmod;
    if Hashtbl.length used > n then grow ()
  in
  grow ();
  code := !code @ List.concat_map (fun (l, _, _, lines) -> if Hashtbl.mem used l then lines else []) divmod;
  slots := List.filter (fun (l, _) -> Hashtbl.mem used l) !slots;
  (* RAM に置くもの: (名前, バイト数)。大域変数、関数の変数、配列の順。 *)
  let w t = if Ast.wide t then 2 else 1 in
  let vars =
    List.map (fun (x, t, _) -> x, w t) p.globals
    @ List.map (fun (x, t) -> x, if t = U8 then 1 else 2) !slots
    @ List.map (fun (x, t, n) -> x, n * w t) p.arrays
    @ List.rev !frames
  in
  (* 256 バイト以下の配列は、ページをまたがない番地に置く *)
  let equs, last =
    List.fold_left
      (fun (l, at) (x, k) ->
        let at = if k > 2 && k <= 256 && (at land 0xff) + k > 256 then (at lor 0xff) + 1 else at in
        Equ (x, Num at) :: l, at + k)
      ([], tg.ram) vars
  in
  let size = last - tg.ram in
  ram := vars;
  let hl = R "hl" and num n = I (Num n) in
  let clear =
    if size = 0 then []
    else if size = 1 then [ Ins ("xor", [ R "a" ]); Ins ("ld", [ M (num tg.ram); R "a" ]) ]
    else [
      Ins ("ld", [ hl; num tg.ram ]); Ins ("ld", [ R "de"; num (tg.ram + 1) ]);
      Ins ("ld", [ R "bc"; num (size - 1) ]); Ins ("ld", [ M hl; num 0 ]); Ins ("ldir", []);
    ]
  in
  let init =
    List.concat_map
      (fun (x, t, v) ->
        if v = 0 then []
        else if Ast.wide t then [ Ins ("ld", [ hl; num v ]); Ins ("ld", [ M (I (Sym x)); hl ]) ]
        else [ Ins ("ld", [ R "a"; num v ]); Ins ("ld", [ M (I (Sym x)); R "a" ]) ])
      p.globals
    @ List.concat_map                                 (* タスクは「終わった」状態から始まる *)
        (fun t -> [ Ins ("ld", [ hl; I (Sym (t ^ ".done")) ]); Ins ("ld", [ M (I (Sym (t ^ ".pc"))); hl ]) ])
        !tasks
  in
  let strs =
    Hashtbl.fold
      (fun s l acc ->
        Label l :: Db (List.map (fun ch -> Num (Char.code ch)) (List.of_seq (String.to_seq s)) @ [ Num 0 ]) :: acc)
      Cps.strs []
  in
  let datas =
    List.concat_map
      (fun (x, t, vs) ->
        let es = List.map (fun v -> Num v) vs in
        [ Fit (List.length vs * w t); Label x; (if Ast.wide t then Dw es else Db es) ])
      (List.filter (fun (x, _, _) -> Hashtbl.mem used x) p.datas)        (* 使わなかった表は ROM に入れない *)
  in
  (* 表にした関数: 256 バイト境界に下位 256 個、16bit ならすぐ次のページに上位 256 個 *)
  let luts =
    List.concat_map
      (fun (f, t, vs) ->
        [ Align 256; Label (f ^ ".lut"); Db (List.map (fun v -> Num (v land 0xff)) vs) ]
        @ if Ast.wide t then [ Db (List.map (fun v -> Num (v lsr 8)) vs) ] else [])
      p.luts
  in
  let body =
    tg.head
    @ [ Label "start" ] @ clear @ init
    @ [ Ins ("call", [ I (Sym "main") ]) ] @ tg.exit
    @ !code @ strs @ datas @ !tables @ luts @ List.rev equs
  in
  if tg.calslt then calslt_wrap p.exts body else body

(* 呼び出し規約は、呼ばれる側から順に、その関数のコードだけを見て決まる。呼ぶ側で値を移す手間（HL から IX へ
   push / pop、など）は入らない。そこで、1 回目に出したコードから、呼ぶ所ごとに各引数の値がどこにあったかを
   集め、2 回目は、引数の置き場所の値段にその手間（呼ぶ所の重みで平均した時間）を足して、全体を決め直す。
   関数の値段の合計が安くなった方を採る。最適化ありのときだけ。 *)
let program ~opt tg p fns =
  if not opt then program1 ~opt tg p fns
  else begin
    Gen.calls := [];
    total := 0.;
    Hashtbl.reset first_price;
    Hashtbl.reset first_res;
    let first = program1 ~opt tg p fns in
    let rep1 = !report and ram1 = !ram and t1 = !total in
    let sites = Hashtbl.create 64 in
    List.iter
      (fun (g, n, src, wide, w) ->
        let k = (g, n) in
        Hashtbl.replace sites k ((src, wide, w) :: Option.value ~default:[] (Hashtbl.find_opt sites k)))
      !Gen.calls;
    Gen.calls := [];
    let hint g n h =
      match Hashtbl.find_opt sites (g, n) with
      | None -> 0.
      | Some l ->
        let sw = List.fold_left (fun s (_, _, w) -> s +. w) 0. l in
        let st = List.fold_left (fun s (src, wide, w) -> s +. (w *. float (move_t src h wide))) 0. l in
        4. *. st /. Float.max sw 1e-9
    in
    total := 0.;
    let second = program1 ~hint ~opt tg p fns in
    Gen.calls := [];
    if !total < t1 then second else (report := rep1; ram := ram1; first)
  end
