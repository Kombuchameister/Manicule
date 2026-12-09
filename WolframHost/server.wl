(* Manicule's Wolfram host: runs Wolfram Language code sent by the app on the iPad and answers with the result as TeX.

   POST /run   {"code": "..."}   with  Authorization: Bearer <token>
     → {"ok": true,  "tex": "...", "text": "...", "messages": [...], "seconds": 0.12}
     → {"ok": true,  "plot": {"curves": [{"segments": [[x, y, x, y, ...], ...], "dots": [x, y, ...]}, ...],
                              "x": [x0, x1], "y": [y0, y1], "aspect": 0.62}, "tex": "", "text": "...", ...}
       for a 2D plot of curves and points, which the app draws itself
     → {"ok": false, "error": "...", "messages": [...]}
   GET  /health                  with the same header → {"ok": true, "version": "15.0 ..."}

   Each request runs on its own, in a fresh context, so the code it was sent with reproduces its result alone. Started by
   start.sh, which binds it to this Mac's Tailscale address and runs the kernel in a macOS sandbox (sandbox.sb): no outgoing
   network, no writes outside ~/Library, no reads of keys, mail or documents. The list of blocked functions below is a second fence, not the first. *)

$token = Environment["MANICULE_WOLFRAM_TOKEN"];
$address = Environment["MANICULE_WOLFRAM_ADDRESS"];
If[!StringQ[$token] || StringLength[$token] < 16 || !StringQ[$address],
  Print["MANICULE_WOLFRAM_TOKEN and MANICULE_WOLFRAM_ADDRESS must be set; start the host with start.sh."]; Exit[1]];

$timeLimit = 30;
(* Minutes without a request after which the host stops, freeing the kernel and its licence slot. The wake listener
   (wake.sh, installed by install.sh) starts it again when the app asks. *)
$idleMinutes = Replace[Quiet@ToExpression[Environment["MANICULE_WOLFRAM_IDLE_MINUTES"]], Except[_Integer?Positive] -> 20];
$lastActive = AbsoluteTime[];
$memoryLimit = 2*^9;
$maxBody = 200000;

(* Functions that reach outside the kernel: files, processes, the network, or building code from strings past this check. *)
$blocked = {"Run", "RunProcess", "StartProcess", "KillProcess", "Import", "ImportString", "ImportByteArray", "Get", "Needs",
  "Read", "ReadList", "ReadLine", "ReadString", "ReadByteArray", "OpenRead", "OpenWrite", "OpenAppend", "Put", "PutAppend",
  "Export", "Save", "DumpSave", "DeleteFile", "DeleteDirectory", "CreateDirectory", "CreateFile", "CopyFile",
  "RenameFile", "SetDirectory", "FileNames", "URLRead", "URLExecute", "URLFetch", "URLSubmit", "URLDownload", "URLSave",
  "SystemOpen", "Install", "LinkLaunch", "LinkCreate", "LinkConnect", "ExternalEvaluate", "StartExternalSession",
  "SocketConnect", "SocketListen", "SocketOpen", "SendMail", "Quit", "Exit", "ToExpression", "Symbol", "MakeExpression",
  "Uncompress", "BinaryDeserialize", "BinaryWrite", "WriteString", "Write", "CloudDeploy", "CloudEvaluate", "CloudPut",
  "CloudGet", "Environment", "SetEnvironment", "Names", "Definition", "LibraryFunctionLoad", "Interpreter", "Databin",
  "ServiceConnect", "ServiceExecute", "ResourceFunction", "ResourceObject", "LocalSubmit", "ParallelEvaluate",
  "LaunchKernels", "RemoteEvaluate", "SystemCredential", "Encrypt", "Decrypt"};

log[parts__] := Print[DateString[{"Hour", ":", "Minute", ":", "Second"}], "  ", parts];

(* Pieces of a request that arrive apart, by socket, until the body is all there. *)
$pending = <||>;

reason[200] = "OK"; reason[400] = "Bad Request"; reason[401] = "Unauthorized"; reason[404] = "Not Found";
reason[413] = "Payload Too Large";

respond[socket_, status_Integer, answer_Association] := Module[{body, head},
  body = ExportByteArray[answer, "RawJSON", "Compact" -> True];
  head = "HTTP/1.1 " <> ToString[status] <> " " <> reason[status] <> "\r\nContent-Type: application/json; charset=utf-8\r\n" <>
    "Content-Length: " <> ToString[Length[body]] <> "\r\nConnection: close\r\n\r\n";
  Quiet[BinaryWrite[socket, Join[StringToByteArray[head, "ISO8859-1"], body]]];
  Quiet[Close[socket]];
  $pending = KeyDrop[$pending, Key[socket]];
];

symbolNames[held_] := DeleteDuplicates @ Cases[held, s_Symbol :> SymbolName[Unevaluated[s]], {0, Infinity}, Heads -> True];

(* Where code that doesn't parse goes wrong, for the assistant to fix it. *)
parseError[code_String] := With[{n = SyntaxLength[code], length = StringLength[code]},
  If[n > length,
    "The code doesn't parse as Wolfram Language: it ends before it is complete (a bracket, brace or quote left open?).",
    "The code doesn't parse as Wolfram Language: it stops making sense at character " <> ToString[n + 1] <> " of " <>
      ToString[length] <> ", after \"" <> StringTake[code, {Max[1, n - 20], Max[1, n]}] <> "\"."]];

(* TeX for a result. A result that holds only under conditions is shown with them, not in TeXForm's box. *)
texOf[ConditionalExpression[value_, condition_]] :=
  ToString[TeXForm[value]] <> "\\quad \\text{for } " <> ToString[TeXForm[condition]];
texOf[result_] := ToString[TeXForm[result]];

(* What comes back unchanged when Wolfram can't do it. *)
$unevaluated = (Integrate | Sum | Product | Limit | Solve | DSolve | NSolve | RSolve | Reduce | Minimize | Maximize |
  LaplaceTransform | InverseLaplaceTransform | FourierTransform | InverseFourierTransform | Residue | SeriesCoefficient)[___];

clip[s_String, n_Integer] := If[StringLength[s] > n, StringTake[s, n] <> " …", s];

(* A 2D plot as data the app draws in its own style: each curve's lines and dots, grouped by the colour Wolfram gave
   them, in the order it gave them, with the plot's ranges and its height over its width. Wolfram does the hard part
   (adaptive sampling, gaps at poles, implicit curves, solving differential equations); the app only draws. A string
   says why a picture can't be drawn this way. *)
$colour = _RGBColor | _Hue | _GrayLevel | _CMYKColor | _LABColor | _XYZColor | _LCHColor | _LUVColor;
$maxPoints = 40000;

(* Coordinates kept to about six significant digits of the plot's span, so the answer stays small. *)
rounded[points_, {{x0_, x1_}, {y0_, y1_}}] := With[{
    dx = 10^(Floor[Log10[Max[x1 - x0, 10^-12]]] - 5), dy = 10^(Floor[Log10[Max[y1 - y0, 10^-12]]] - 5)},
  N @ Flatten[{Round[#[[1]], dx], Round[#[[2]], dy]} & /@ points]];

plotData[result_] := Module[{g = result /. Legended[shown_, ___] :> shown, primitives, range, groups, curves, aspect},
  Which[
    !FreeQ[g, _Graphics3D], Return["It is a 3D plot; the app draws only 2D plots of curves and points for now."],
    Head[g] =!= Graphics, Return["It isn't a single plot (a grid, row or list of them?); make it one plot, with Show if need be."]];
  (* Only what is drawn: an Annotation's second part holds the plot's settings, functions among them, not drawing. *)
  primitives = Normal[First[g]] /. Annotation[shown_, ___] :> shown;
  Which[
    !FreeQ[primitives, _Polygon | _Rectangle | _Disk | _FilledCurve],
      Return["It shades areas (Filling, or a density or shaded contour plot); the app draws only curves and points for " <>
        "now. Plot it without shading: no Filling, and a ContourPlot of equations or with ContourShading -> None."],
    !FreeQ[primitives, _Inset],
      Return["It sets plots or pictures inside one another or side by side (a grid or row?); make it one plot, with Show if need be."],
    !FreeQ[primitives, _Arrow | _Raster | _Text],
      Return["It has arrows, text or a raster image; the app draws only curves and points for now."]];
  range = Quiet[PlotRange /. AbsoluteOptions[g, PlotRange]];
  If[!MatchQ[range, {{_?NumericQ, _?NumericQ}, {_?NumericQ, _?NumericQ}}], Return["Its plot range couldn't be read."]];
  range = N[range];
  groups = Cases[primitives, part_List /; MemberQ[part, _Line | _Point] :> {
      Last[Cases[part, $colour, Infinity], None],
      Cases[part, Line[p_] :> If[ArrayDepth[p] === 3, Sequence @@ p, p]],
      Join @@ Cases[part, Point[p_] :> If[ArrayDepth[p] === 2, p, {p}]]},
    Infinity];
  If[Total[Length /@ Flatten[groups[[All, 2 ;;]], 1]] > $maxPoints,
    Return["It has more than " <> ToString[$maxPoints] <> " points; plot fewer."]];
  curves = Values @ GroupBy[groups, First -> Rest, {Join @@ #[[All, 1]], Join @@ #[[All, 2]]} &];
  curves = Select[
    <|"segments" -> (rounded[N[#], range] & /@ Select[#[[1]], MatrixQ[#, NumericQ] && Length[#] >= 2 &]),
      "dots" -> If[MatrixQ[#[[2]], NumericQ], rounded[N[#[[2]]], range], {}]|> & /@ curves,
    #segments =!= {} || #dots =!= {} &];
  If[curves === {}, Return["It has no curves or points to draw."]];
  aspect = Quiet[AspectRatio /. AbsoluteOptions[g, AspectRatio]];
  aspect = If[NumericQ[aspect], N[aspect], (range[[2, 2]] - range[[2, 1]]) / (range[[1, 2]] - range[[1, 1]])];
  <|"curves" -> curves, "x" -> range[[1]], "y" -> range[[2]], "aspect" -> aspect|>
];

run[code_String] := Module[{context = "ManiculeRun" <> ToString[$ModuleNumber] <> "`", held, bad, data, result, answer, start},
  answer = Block[{$Context = context, $ContextPath = {"System`", context}, $MessagePrePrint = InputForm},
    (* Syntax is checked on its own: a name the host itself uses, such as m or p, makes ToExpression warn that it is in
       two contexts, which is harmless here and is no reason to refuse the code. *)
    held = If[SyntaxQ[code], Quiet[ToExpression[code, InputForm, Hold]], $Failed];
    Which[
      held === $Failed,
        <|"ok" -> False, "error" -> parseError[code], "messages" -> {}|>,
      (bad = Intersection[symbolNames[held], $blocked]) =!= {},
        <|"ok" -> False, "error" -> "Not allowed on this host: " <> StringRiffle[bad, ", "] <>
          ". Only computation runs here: no files, processes or network.", "messages" -> {}|>,
      True,
        start = AbsoluteTime[];
        data = EvaluationData[TimeConstrained[MemoryConstrained[ReleaseHold[held], $memoryLimit, $memoryOut], $timeLimit, $timeOut]];
        result = data["Result"];
        Which[
          result === $timeOut,
            <|"ok" -> False, "error" -> "It ran past " <> ToString[$timeLimit] <> " seconds and was stopped.",
              "messages" -> (clip[StringTrim@StringReplace[#, Whitespace -> " "], 500] & /@ data["MessagesText"])|>,
          result === $memoryOut,
            <|"ok" -> False, "error" -> "It needed more than 2 GB of memory and was stopped.", "messages" -> {}|>,
          (* k_E is a pattern in Wolfram Language, not a variable: whatever it is in comes back as it went in. *)
          !FreeQ[result, _Pattern | _Blank],
            <|"ok" -> False, "error" -> "The code uses an underscore in a name, such as k_E: in Wolfram Language that " <>
              "makes a pattern, not a variable, so nothing was worked out. Write it as Subscript[k, \"E\"] and run it again.",
              "messages" -> {}|>,
          MatchQ[result, $unevaluated | ConditionalExpression[$unevaluated, _]],
            <|"ok" -> False, "error" -> "Wolfram couldn't work this out: it came back unchanged as " <>
              clip[ToString[result, InputForm], 300] <> ". Check the code, or give assumptions, and run it again; " <>
              "don't present this as a result.",
              "messages" -> (clip[StringTrim@StringReplace[#, Whitespace -> " "], 500] & /@ data["MessagesText"])|>,
          !FreeQ[result, _Graphics | _Graphics3D | _Graph | _Image | _Legended],
            With[{plot = plotData[result]},
              If[AssociationQ[plot],
                <|"ok" -> True, "plot" -> plot, "tex" -> "", "text" -> clip[ToString[Head[result]], 100],
                  "messages" -> (clip[StringTrim@StringReplace[#, Whitespace -> " "], 500] & /@ data["MessagesText"]),
                  "seconds" -> Round[AbsoluteTime[] - start, 0.01]|>,
                <|"ok" -> False, "error" -> "The result is a picture the app can't draw: " <> plot,
                  "messages" -> (clip[StringTrim@StringReplace[#, Whitespace -> " "], 500] & /@ data["MessagesText"])|>]],
          True,
            <|"ok" -> True,
              "tex" -> If[result === Null, "", clip[texOf[result], 20000]],
              "text" -> If[result === Null, "", clip[ToString[result, InputForm], 4000]],
              "messages" -> (clip[StringTrim@StringReplace[#, Whitespace -> " "], 500] & /@ data["MessagesText"]),
              "seconds" -> Round[AbsoluteTime[] - start, 0.01]|>]
    ]
  ];
  Quiet[Remove[context <> "*"]];
  answer
];

handle[socket_, request_ByteArray] := Module[{text, split, lines, method, path, headers, auth, body, code, answer},
  text = ByteArrayToString[request, "ISO8859-1"];
  split = First[StringPosition[text, "\r\n\r\n", 1], {}];
  lines = StringSplit[StringTake[text, split[[1]] - 1], "\r\n"];
  {method, path} = Replace[StringSplit[First[lines, ""]], {{m_, p_, ___} :> {m, p}, _ -> {"", ""}}];
  headers = Association @ Cases[StringSplit[Rest[lines], ":", 2], {k_, v_} :> ToLowerCase[StringTrim[k]] -> StringTrim[v]];
  auth = Lookup[headers, "authorization", ""];
  If[auth =!= "Bearer " <> $token,
    log["refused ", method, " ", path, ": wrong or missing token"];
    Return[respond[socket, 401, <|"ok" -> False, "error" -> "Wrong or missing token."|>]]];
  Which[
    (* The app asks often while a session runs, to show whether the host is up; that alone doesn't keep it running. *)
    method === "GET" && path === "/health",
      respond[socket, 200, <|"ok" -> True, "version" -> $Version, "idleMinutes" -> $idleMinutes|>],
    method === "POST" && path === "/stop",
      log["Asked to stop."];
      respond[socket, 200, <|"ok" -> True|>];
      $stopping = True,
    method === "POST" && path === "/run",
      body = Quiet @ Check[ImportByteArray[request[[split[[2]] + 1 ;;]], "RawJSON"], $Failed];
      code = If[AssociationQ[body], Lookup[body, "code", Missing[]], Missing[]];
      If[!StringQ[code] || StringTrim[code] === "",
        respond[socket, 400, <|"ok" -> False, "error" -> "Send JSON with the code in \"code\"."|>],
        $lastActive = AbsoluteTime[];
        log["run: ", clip[StringReplace[code, "\n" -> " "], 120]];
        answer = run[code];
        log[If[answer["ok"], "  -> " <> clip[answer["text"], 120], "  x " <> answer["error"]]];
        respond[socket, 200, answer]],
    True,
      respond[socket, 404, <|"ok" -> False, "error" -> "Use POST /run or GET /health."|>]
  ]
];

received[event_Association] := Module[{socket = event["SourceSocket"], data, text, split, length},
  data = Join[Lookup[$pending, Key[socket], ByteArray[{}]], event["DataByteArray"]];
  If[Length[data] > $maxBody, Return[respond[socket, 413, <|"ok" -> False, "error" -> "Too large."|>]]];
  text = ByteArrayToString[data, "ISO8859-1"];
  split = First[StringPosition[text, "\r\n\r\n", 1], None];
  If[split === None, $pending[socket] = data; Return[]];
  length = ToExpression @ First[StringCases[StringTake[text, split[[1]]],
    RegularExpression["(?i)\r\ncontent-length:\\s*(\\d+)"] -> "$1"], "0"];
  If[Length[data] - split[[2]] < length, $pending[socket] = data; Return[]];
  $pending = KeyDrop[$pending, Key[socket]];
  handle[socket, data]
];

listener = SocketListen[$address, received, HandlerFunctionsKeys -> {"SourceSocket", "DataByteArray"}];
If[Head[listener] =!= SocketListener, log["Couldn't listen on ", $address]; Exit[1]];
log["Manicule's Wolfram host is listening on ", $address, " (", $Version, ")"];
$stopping = False;
While[!$stopping && AbsoluteTime[] - $lastActive < 60 $idleMinutes, Pause[0.1]];
If[!$stopping, log["No runs for ", $idleMinutes, " minutes: stopping."]];
(* Lets the answer to a stop request go out, and closes the listener before the kernel goes. *)
Pause[0.3];
Quiet[DeleteObject[listener]];
Exit[0];
