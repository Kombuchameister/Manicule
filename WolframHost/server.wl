(* Manicule's Wolfram host: runs Wolfram Language code sent by the app on the iPad and answers with the result as TeX.

   POST /run   {"code": "..."}   with  Authorization: Bearer <token>
     → {"ok": true,  "tex": "...", "text": "...", "messages": [...], "seconds": 0.12}
     → {"ok": true,  "plot": {"curves": [{"segments": [[x, y, x, y, ...], ...], "dots": [x, y, ...]}, ...],
                              "x": [x0, x1], "y": [y0, y1], "aspect": 0.62}, "tex": "", "text": "...", ...}
       for a 2D plot of curves and points, which the app draws itself
     → {"ok": true,  "picture": {"light": "<base64 PDF>", "dark": "<base64 PDF>"}, "tex": "", ...}
       for any other 2D plot (shading, fills, arrows, colour maps), drawn by Wolfram for light paper and for dark
     → {"ok": true,  "model": {"x": [x0, x1], "y": [...], "z": [...], "ratios": [1, 1, 0.4], "box": true, "axes": true,
                               "labels": ["x", "y", ""], "surfaces": [...], "lines": [...], "dots": [...], "solids": [...]}, ...}
       for a 3D plot, which the app draws as a model the user can turn (see modelOf)
     → {"ok": false, "error": "...", "messages": [...]}
   The request may carry the app's colours, {"code": "...", "style": {"ink": ["#1B2230", "#F7F1E3"],
   "palette": [["#2F4DA0", "#A6BBFF"], ...]}}, each light then dark: a picture's frame and labels take the ink, and
   in the dark picture each palette colour the code used is swapped for its dark one.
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
  (* Closed later, not now: closing at once threw away whatever of a large answer (a picture of a megabyte or more)
     hadn't gone out yet, about one time in two, and the app waited for the rest until it gave up. The app closes the
     connection itself once it has read Content-Length bytes; this only clears up after one that never does. *)
  $closing[socket] = AbsoluteTime[];
  $pending = KeyDrop[$pending, Key[socket]];
];

$closing = <||>;
$closeAfter = 120;
closeFinished[] := With[{due = Keys @ Select[$closing, AbsoluteTime[] - # > $closeAfter &]},
  Scan[Quiet[Close[#]] &, due];
  $closing = KeyDrop[$closing, due]];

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
    Head[g] === Graphics3D, Return[$model],
    !FreeQ[g, _Graphics3D], Return["It holds 3D plots inside something else (a row, grid or list); the app shows one 3D plot at a time, so return just one."],
    Head[g] =!= Graphics, Return[$picture]];
  (* Only what is drawn: an Annotation's second part holds the plot's settings, functions among them, not drawing. *)
  primitives = Normal[First[g]] /. Annotation[shown_, ___] :> shown;
  (* Areas, arrows, text, rasters and plots set inside one another are left to Wolfram to draw, as a picture. *)
  If[!FreeQ[primitives, _Polygon | _Rectangle | _Disk | _FilledCurve | _Inset | _Arrow | _Raster | _Text], Return[$picture]];
  range = Quiet[PlotRange /. AbsoluteOptions[g, PlotRange]];
  If[!MatchQ[range, {{_?NumericQ, _?NumericQ}, {_?NumericQ, _?NumericQ}}], Return[$picture]];
  range = N[range];
  groups = Cases[primitives, part_List /; MemberQ[part, _Line | _Point] :> {
      Last[Cases[part, $colour, Infinity], None],
      Cases[part, Line[p_] :> If[ArrayDepth[p] === 3, Sequence @@ p, p]],
      Join @@ Cases[part, Point[p_] :> If[ArrayDepth[p] === 2, p, {p}]]},
    Infinity];
  If[Total[Length /@ Flatten[groups[[All, 2 ;;]], 1]] > $maxPoints, Return[$picture]];
  curves = Values @ GroupBy[groups, First -> Rest, {Join @@ #[[All, 1]], Join @@ #[[All, 2]]} &];
  curves = Select[
    <|"segments" -> (rounded[N[#], range] & /@ Select[#[[1]], MatrixQ[#, NumericQ] && Length[#] >= 2 &]),
      "dots" -> If[MatrixQ[#[[2]], NumericQ], rounded[N[#[[2]]], range], {}]|> & /@ curves,
    #segments =!= {} || #dots =!= {} &];
  If[curves === {}, Return[$picture]];
  aspect = Quiet[AspectRatio /. AbsoluteOptions[g, AspectRatio]];
  aspect = If[NumericQ[aspect], N[aspect], (range[[2, 2]] - range[[2, 1]]) / (range[[1, 2]] - range[[1, 1]])];
  <|"curves" -> curves, "x" -> range[[1]], "y" -> range[[2]], "aspect" -> aspect|>
];

(* A plot drawn by Wolfram, as PDF for light paper and for dark: transparent, its frame, ticks and labels in the app's
   ink, and in the dark one each of the app's curve colours that the code used swapped for its dark twin. A mesh of
   many polygons (shaded contours, densities, colour maps) is set as one raster filling the plot range, or a PDF viewer
   shows hairline seams between the polygons; lines, frame and labels stay vector, and so do a few large areas, such
   as Filling, which have no seams. The page is clear only when the export itself is told Background -> None. *)
$picture = "picture";
$rasterSide = 1000;
$meshFaces = 200;

(* How many polygon faces a plot draws, a GraphicsComplex's included. *)
faces[g_] := Total @ Cases[Normal[First[g]], Polygon[p_, ___] :> If[ArrayDepth[p] === 3 || (ListQ[p] && ListQ[First[p, None]] && ListQ[First[First[p, None], None]]), Length[p], 1], Infinity];
$maxPicture = 6*^6;

hexColour[h_String] := With[{digits = StringDelete[h, "#"]},
  If[StringMatchQ[digits, Repeated[HexadecimalCharacter, {6}]], RGBColor @@ (IntegerDigits[FromDigits[digits, 16], 256, 3] / 255.), None]];

(* The colours sent with a request, read; Wolfram's own ink when none were sent. *)
styleOf[body_] := Module[{style = If[AssociationQ[body], Lookup[body, "style", <||>], <||>], ink, palette},
  style = If[AssociationQ[style], style, <||>];
  ink = hexColour /@ Select[Replace[Lookup[style, "ink", {}], Except[_List] -> {}], StringQ];
  If[!MatchQ[ink, {_RGBColor, _RGBColor}], ink = {Black, White}];
  palette = Select[Cases[Replace[Lookup[style, "palette", {}], Except[_List] -> {}], {l_String, d_String} :> {hexColour[l], hexColour[d]}],
    FreeQ[#, None] &];
  <|"ink" -> ink, "palette" -> palette|>];

(* Each light palette colour in the plot, as the code wrote it or rounded, made its dark twin, keeping any opacity. *)
twin[c_RGBColor, palette_] := With[{near = SelectFirst[palette, Norm[List @@ c[[1 ;; 3]] - List @@ #[[1]]] < 0.02 &, None]},
  Which[near === None, c, Length[c] == 4, Append[near[[2]], c[[4]]], True, near[[2]]]];
darkened[g_, palette_] := If[palette === {}, g, g /. c : RGBColor[_?NumericQ, _?NumericQ, _?NumericQ, ___] :> twin[c, palette]];

flattened[g_Graphics] := Module[{range = Quiet[PlotRange /. AbsoluteOptions[g, PlotRange]], aspect, image},
  If[(FreeQ[First[g], _Raster] && faces[g] < $meshFaces) || !MatchQ[range, {{_?NumericQ, _?NumericQ}, {_?NumericQ, _?NumericQ}}], Return[g]];
  aspect = Replace[Quiet[AspectRatio /. AbsoluteOptions[g, AspectRatio]], Except[_?NumericQ] -> 1];
  image = Rasterize[Graphics[First[g], PlotRange -> range, PlotRangePadding -> None, ImagePadding -> None, Frame -> False,
      Axes -> False, AspectRatio -> Full, ImageSize -> Round[$rasterSide {1, aspect} / Max[1, aspect]]], Background -> None];
  Graphics[{Raster[Reverse[ImageData[image]], Transpose[range]]}, Sequence @@ Options[g], PlotRange -> range]];
flattened[other_] := other;

styled[g_Graphics, ink_] := Show[g, Background -> None, BaseStyle -> {ink}, AxesStyle -> ink, FrameStyle -> ink, LabelStyle -> ink];
styled[other_, _] := other;

pictureOf[result_, style_] := Module[{g = result /. Legended[shown_, ___] :> shown, light, dark},
  light = Quiet @ ExportByteArray[styled[flattened[g], style["ink"][[1]]], "PDF", Background -> None];
  dark = Quiet @ ExportByteArray[styled[flattened[darkened[g, style["palette"]]], style["ink"][[2]]], "PDF", Background -> None];
  Which[
    !ByteArrayQ[light] || !ByteArrayQ[dark], "Wolfram couldn't export it as a picture.",
    Length[light] + Length[dark] > $maxPicture, "The picture is too large to send (over " <> ToString[Round[$maxPicture / 10^6]] <>
      " MB); plot it with fewer points or a coarser mesh.",
    True, <|"light" -> BaseEncode[light], "dark" -> BaseEncode[dark]|>]];

(* A 3D plot as a model the app draws and turns itself: Wolfram's surfaces as triangles with their normals, its lines
   and points, and its solids (spheres, cylinders, cones, cuboids, tubes, arrows) as what they are, each with the colour
   Wolfram gave it and, for the app's own palette colours, its dark twin. Coordinates stay the plot's; the app sets them
   in a box of the plot's proportions, draws the box, ticks and labels in its ink, and lights it. Numbers go as
   little-endian binary in base64: 32-bit floats, 32-bit indices, and bytes for colours. A string says why it can't. *)
$model = "model";
$maxTriangles = 300000;
$maxModel = 8*^6;
$styleHeads = $colour | _Opacity | _Directive | _Thickness | _AbsoluteThickness | _FaceForm | _EdgeForm | _Specularity |
  _Glow | _PointSize | _AbsolutePointSize | _Dashing | _AbsoluteDashing | _Arrowheads | _CapForm | _JoinForm | _Lighting |
  _Rule | _RuleDelayed;

floats[list_] := If[list === {}, "", BaseEncode[ExportByteArray[N @ Flatten[list], "Real32", ByteOrdering -> -1]]];
indices[list_] := If[list === {}, "", BaseEncode[ExportByteArray[Flatten[list], "UnsignedInteger32", ByteOrdering -> -1]]];
bytes[list_] := If[list === {}, "", BaseEncode[ByteArray[Round[255 Clip[N @ Flatten[list], {0, 1}]]]]];

rgb[c_] := Replace[Quiet @ ColorConvert[c, "RGB"], {RGBColor[r_, g_, b_, ___] :> N[{r, g, b}], _ -> None}];
alpha[c_] := Replace[Quiet @ ColorConvert[c, "RGB"], {RGBColor[_, _, _, a_] :> N[a], _ -> None}];

(* What a style directive changes of what follows it. *)
restyled[state_, c : $colour] := With[{a = alpha[c]},
  If[rgb[c] === None, state, Join[state, <|"colour" -> rgb[c]|>, If[a === None, <||>, <|"opacity" -> a|>]]]];
restyled[state_, Opacity[a_?NumericQ, c___]] := Append[If[{c} === {}, state, restyled[state, c]], "opacity" -> N[a]];
restyled[state_, Directive[d___]] := Fold[restyled, state, {d}];
restyled[state_, FaceForm[f_, ___]] := restyled[state, f];
restyled[state_, Thickness[t_?NumericQ]] := Append[state, "width" -> N[t]];
restyled[state_, AbsoluteThickness[t_?NumericQ]] := Append[state, "width" -> N[t / 360]];
restyled[state_, PointSize[t_?NumericQ]] := Append[state, "size" -> N[t]];
restyled[state_, AbsolutePointSize[t_?NumericQ]] := Append[state, "size" -> N[t / 360]];
restyled[state_, Arrowheads[s_?NumericQ, ___]] := Append[state, "head" -> N[s]];
restyled[state_, Arrowheads[{{s_?NumericQ, ___}, ___}, ___]] := Append[state, "head" -> N[s]];
restyled[state_, _] := state;

(* Every drawn primitive, with the style it is drawn in, sown under its kind. *)
walked[list_List, state_] := (Fold[If[MatchQ[#2, $styleHeads], restyled[#1, #2], walked[#2, #1]; #1] &, state, list];);
walked[Style[p_, d___], state_] := walked[p, Fold[restyled, state, {d}]];
walked[GraphicsComplex[points_, primitives_, options___], state_] := walked[primitives, Join[state, <|
  "points" -> N[points], "normals" -> Replace[Lookup[Cases[{options}, _Rule], VertexNormals, None], Except[_?(MatrixQ[#, NumericQ] &)] -> None],
  "vertexColours" -> Replace[Lookup[Cases[{options}, _Rule], VertexColors, None], {
    c_?(MatrixQ[#, NumericQ] &) :> c[[All, 1 ;; 3]], c_List :> Replace[rgb /@ c, l_ /; MemberQ[l, None] -> None], _ -> None}],
  "faces" -> !FreeQ[primitives, _Polygon]|>]];
walked[(GraphicsGroup | Annotation | Tooltip | Mouseover | Hyperlink | StatusArea | PopupWindow | Button | EventHandler)[p_, ___], state_] := walked[p, state];
walked[Scale[p_, {1, 1, 1} | 1, ___], state_] := walked[p, state];
walked[(Translate | Rotate | Scale | GeometricTransformation)[___], _] := Sow["moved", "refused"];
walked[Polygon[p_, ___], state_] := Sow[{state, p}, "polygon"];
walked[Line[p_, ___], state_] := Sow[{state, p}, "line"];
walked[Point[p_, ___], state_] := Sow[{state, p}, "point"];
walked[solid : (_Sphere | _Ball | _Cylinder | _Cone | _Cuboid | _Tube | _Arrow), state_] := Sow[{state, solid}, "solid"];
walked[Text[___] | Inset[___], _] := Null;
walked[other_ /; MatchQ[Head[other], Symbol] && MemberQ[{"Graphics3D", "Graphics"}, SymbolName[Head[other]]], _] := Sow["nested", "refused"];
walked[_, _] := Null;

(* Coordinates of primitives inside a GraphicsComplex are indices into its points. *)
located[state_, p_] := If[ListQ[state["points"]] && ArrayQ[p, _, IntegerQ], state["points"][[p]], N[p]];

(* A primitive's runs of corners, one or many: inside a GraphicsComplex as indices into its points, else as coordinates. *)
runsOf[state_, p_] := If[ListQ[state["points"]],
  If[ArrayQ[p, 1, IntegerQ], {p}, Select[p, ArrayQ[#, 1, IntegerQ] &]],
  If[MatrixQ[p, NumericQ], {N[p]}, N /@ Select[p, MatrixQ[#, NumericQ] &]]];
pathsOf[state_, p_] := With[{runs = runsOf[state, p]},
  Select[If[ListQ[state["points"]], state["points"][[#]] & /@ runs, runs], MatrixQ[#, NumericQ] && Length[First[#]] == 3 &]];

(* Corners joined from the first: Wolfram's plot polygons are convex. *)
fan[polygons_] := Join @@ (With[{n = Length[First[#]]}, If[n < 3, {}, Join @@ Table[#[[All, {1, i, i + 1}]], {i, 2, n - 1}]]] & /@ GatherBy[polygons, Length]);

darkTwin[colour_, palette_] := If[colour === None, None, rgb[twin[RGBColor @@ colour, palette]]];
neutral[colour_] := colour =!= None && Max[colour] - Min[colour] < 0.06;
$wolframGold = {0.880722, 0.611041, 0.142051};

surfacesOf[sown_, palette_] := Module[{groups},
  groups = GatherBy[sown, {#[[1]]["colour"], #[[1]]["opacity"], Hash[#[[1]]["points"]], #[[1]]["vertexColours"] =!= None} &];
  Function[group, Module[{state = group[[1, 1]], inComplex = ListQ[group[[1, 1]]["points"]], triangles, used, at, points, normals, colours},
    If[inComplex,
      triangles = fan[Join @@ (runsOf[#[[1]], #[[2]]] & /@ group)];
      used = Union[Flatten[triangles]];
      at = ConstantArray[0, Length[state["points"]]];
      at[[used]] = Range[0, Length[used] - 1];
      points = state["points"][[used]];
      normals = If[MatrixQ[state["normals"]] && Length[state["normals"]] == Length[state["points"]], state["normals"][[used]], {}];
      colours = If[MatrixQ[state["vertexColours"]] && Length[state["vertexColours"]] == Length[state["points"]], state["vertexColours"][[used]], {}];
      triangles = If[triangles === {}, {}, Partition[at[[Flatten[triangles]]], 3]],
      (* Corners given as coordinates: each polygon its own points. *)
      With[{polygons = Select[Join @@ (runsOf[#[[1]], #[[2]]] & /@ group), Length[First[#, {}]] == 3 &]},
        points = Join @@ polygons;
        triangles = fan[MapThread[Range[#1, #1 + #2 - 1] &, {Most[Prepend[Accumulate[Length /@ polygons], 0]], Length /@ polygons}]];
        normals = {}; colours = {}]];
    If[triangles === {}, Nothing,
      <|"colour" -> Replace[state["colour"], None -> $wolframGold], "dark" -> Replace[darkTwin[state["colour"], palette], None -> $wolframGold],
        "opacity" -> state["opacity"], "count" -> Length[triangles], "points" -> floats[points], "normals" -> floats[normals],
        "colours" -> bytes[colours], "triangles" -> indices[triangles]|>]]] /@ groups];

(* Lines as runs of points, grouped by style. A line among a surface's polygons is its mesh. *)
linesOf[sown_, palette_] := Function[group, Module[{state = group[[1, 1]], paths},
    paths = Select[Join @@ (pathsOf[#[[1]], #[[2]]] & /@ group), Length[#] >= 2 &];
    If[paths === {}, Nothing,
      <|"colour" -> Replace[state["colour"], None -> {0, 0, 0}], "dark" -> Replace[darkTwin[state["colour"], palette], None -> {1, 1, 1}],
        "opacity" -> state["opacity"], "ink" -> (state["colour"] === None || neutral[state["colour"]]), "mesh" -> TrueQ[state["faces"]],
        "width" -> state["width"], "counts" -> Length /@ paths, "points" -> floats[Join @@ paths]|>]]] /@
  GatherBy[sown, {#[[1]]["colour"], #[[1]]["opacity"], TrueQ[#[[1]]["faces"]], #[[1]]["width"]} &];

dotsOf[sown_, palette_] := Function[group, Module[{state = group[[1, 1]], points},
    points = Join @@ (Function[item, With[{p = located[item[[1]], item[[2]]]}, Which[VectorQ[p, NumericQ], {p}, MatrixQ[p, NumericQ], p, True, {}]]] /@ group);
    points = Select[points, Length[#] == 3 &];
    If[points === {}, Nothing,
      <|"colour" -> Replace[state["colour"], None -> {0, 0, 0}], "dark" -> Replace[darkTwin[state["colour"], palette], None -> {1, 1, 1}],
        "ink" -> (state["colour"] === None || neutral[state["colour"]]), "size" -> state["size"], "points" -> floats[points]|>]]] /@
  GatherBy[sown, {#[[1]]["colour"], #[[1]]["size"]} &];

(* A solid as its kind, its points and its radius; -1 for a radius Wolfram leaves to its default. *)
shapeOf[state_, solid_] := Module[{at = located[state, #] &, kind, points, radius = -1},
  Replace[solid, {
    (Sphere | Ball)[] :> (kind = "sphere"; points = {{0, 0, 0}}; radius = 1),
    (Sphere | Ball)[c_, r_: 1] :> (kind = "sphere"; points = If[VectorQ[at[c], NumericQ], {at[c]}, at[c]]; radius = r),
    Cylinder[] :> (kind = "cylinder"; points = {{0, 0, -1}, {0, 0, 1}}; radius = 1),
    Cylinder[e_, r_: 1] :> (kind = "cylinder"; points = at[e]; radius = r),
    Cone[] :> (kind = "cone"; points = {{0, 0, -1}, {0, 0, 1}}; radius = 1),
    Cone[e_, r_: 1] :> (kind = "cone"; points = at[e]; radius = r),
    Cuboid[] :> (kind = "cuboid"; points = {{0, 0, 0}, {1, 1, 1}}),
    Cuboid[a_] :> (kind = "cuboid"; points = {at[a], at[a] + 1}),
    Cuboid[a_, b_] :> (kind = "cuboid"; points = {at[a], at[b]}),
    Arrow[Tube[p_, r_: -1, ___], ___] :> (kind = "arrow"; points = at[p]; radius = r),
    Arrow[p_, ___] :> (kind = "arrow"; points = at[p]),
    Tube[p_, r_: -1, ___] :> (kind = "tube"; points = at[p]; radius = r),
    _ :> (kind = None)}];
  points = N[points];
  Which[
    kind === None || !NumericQ[radius], Nothing,
    (* Several tubes or arrows in one, or several spheres sharing a radius. *)
    MemberQ[{"tube", "arrow"}, kind] && ArrayQ[points, 3, NumericQ],
      Splice[<|"kind" -> kind, "points" -> Flatten[#], "radius" -> N[radius]|> & /@ Select[points, Length[#] >= 2 && Length[First[#]] == 3 &]],
    kind === "sphere" && MatrixQ[points, NumericQ] && Length[First[points]] == 3,
      Splice[<|"kind" -> kind, "points" -> #, "radius" -> N[radius]|> & /@ points],
    MatrixQ[points, NumericQ] && Length[First[points]] == 3 && Length[points] >= 2,
      <|"kind" -> kind, "points" -> Flatten[points], "radius" -> N[radius]|>,
    True, Nothing]];

solidsOf[sown_, palette_] := Function[group, With[{state = group[[1, 1]]},
    With[{shapes = Flatten[{shapeOf[state, #[[2]]] & /@ group}]},
      If[shapes === {}, Nothing,
        <|"colour" -> Replace[state["colour"], None -> $wolframGold], "dark" -> Replace[darkTwin[state["colour"], palette], None -> $wolframGold],
          "opacity" -> state["opacity"], "head" -> state["head"], "shapes" -> shapes|>]]]] /@
  GatherBy[sown, {#[[1]]["colour"], #[[1]]["opacity"], #[[1]]["head"]} &];

labelText[None] = "";
labelText[label_] := With[{plain = label //. {Style[s_, ___] :> s, HoldForm[s_] :> s, Spacer[___] -> ""}},
  Which[StringQ[plain], plain, plain === None, "", True, ToString[Unevaluated[plain], InputForm]]];
labelsOf[g_] := Module[{labels = Quiet[AxesLabel /. Options[g, AxesLabel]]},
  Which[
    ListQ[labels] && Length[labels] == 3, labelText /@ labels,
    labels === None || labels === AxesLabel, {"", "", ""},
    True, {"", "", labelText[labels]}]];

modelOf[result_, style_] := Module[{g = result /. Legended[shown_, ___] :> shown, range, ratios, reaped, kinds, model, size, palette = style["palette"],
    start = <|"colour" -> None, "opacity" -> 1., "width" -> -1, "size" -> -1, "head" -> -1, "points" -> None, "faces" -> False|>},
  range = Quiet[PlotRange /. AbsoluteOptions[g, PlotRange]];
  If[!MatrixQ[range, NumericQ] || Dimensions[range] =!= {3, 2}, Return["Wolfram gave the 3D plot no ranges the app can read."]];
  range = N[range];
  range = If[#[[2]] - #[[1]] > 10^-12 Max[1, Abs[#[[1]]]], #, #[[1]] + {-0.5, 0.5}] & /@ range;
  ratios = Quiet[BoxRatios /. AbsoluteOptions[g, BoxRatios]];
  ratios = If[VectorQ[ratios, NumericQ] && Length[ratios] == 3 && Min[ratios] > 0, N[ratios / Max[ratios]], {1., 1., 0.4}];
  reaped = Last @ Reap[walked[First[g], start], {"polygon", "line", "point", "solid", "refused"}];
  kinds = AssociationThread[{"polygon", "line", "point", "solid", "refused"}, If[# === {}, {}, First[#]] & /@ reaped];
  Which[
    MemberQ[kinds["refused"], "nested"], Return["It sets one plot inside another, which the app can't show in 3D; return a single plot."],
    MemberQ[kinds["refused"], "moved"], Return["It moves or turns parts with Translate, Rotate, Scale or GeometricTransformation, which the app can't show yet; give the parts their coordinates directly."],
    Total[Length /@ Values[KeyDrop[kinds, "refused"]]] == 0, Return["The 3D plot has nothing in it to draw."]];
  model = <|"x" -> range[[1]], "y" -> range[[2]], "z" -> range[[3]], "ratios" -> ratios,
    "box" -> TrueQ[Replace[Quiet[Boxed /. AbsoluteOptions[g, Boxed]], Boxed -> True]],
    "axes" -> MatchQ[Quiet[Axes /. AbsoluteOptions[g, Axes]], True | {True, ___} | {_, True, ___} | {_, _, True}],
    "labels" -> labelsOf[g],
    "surfaces" -> surfacesOf[kinds["polygon"], palette], "lines" -> linesOf[kinds["line"], palette],
    "dots" -> dotsOf[kinds["point"], palette], "solids" -> solidsOf[kinds["solid"], palette]|>;
  Which[
    Total[Lookup[model["surfaces"], "count", 0]] > $maxTriangles,
      "The 3D plot has more than " <> ToString[$maxTriangles] <> " triangles; plot it with fewer PlotPoints or MaxRecursion.",
    (size = Total[StringLength /@ Cases[model, _String, Infinity]]) > $maxModel,
      "The 3D plot is too large to send (" <> ToString[Round[size / 10^6, 0.1]] <> " MB); plot it with fewer points.",
    True, model]];

run[code_String, style_: <|"ink" -> {Black, White}, "palette" -> {}|>] := Module[{context = "ManiculeRun" <> ToString[$ModuleNumber] <> "`", held, bad, data, result, answer, start},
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
              Which[
                AssociationQ[plot],
                  <|"ok" -> True, "plot" -> plot, "tex" -> "", "text" -> clip[ToString[Head[result]], 100],
                    "messages" -> (clip[StringTrim@StringReplace[#, Whitespace -> " "], 500] & /@ data["MessagesText"]),
                    "seconds" -> Round[AbsoluteTime[] - start, 0.01]|>,
                plot === $model,
                  With[{model = modelOf[result, style]},
                    If[AssociationQ[model],
                      <|"ok" -> True, "model" -> model, "tex" -> "", "text" -> clip[ToString[Head[result]], 100],
                        "messages" -> (clip[StringTrim@StringReplace[#, Whitespace -> " "], 500] & /@ data["MessagesText"]),
                        "seconds" -> Round[AbsoluteTime[] - start, 0.01]|>,
                      <|"ok" -> False, "error" -> "The 3D plot can't be shown: " <> model, "messages" -> {}|>]],
                plot === $picture,
                  With[{picture = pictureOf[result, style]},
                    If[AssociationQ[picture],
                      <|"ok" -> True, "picture" -> picture, "tex" -> "", "text" -> clip[ToString[Head[result]], 100],
                        "messages" -> (clip[StringTrim@StringReplace[#, Whitespace -> " "], 500] & /@ data["MessagesText"]),
                        "seconds" -> Round[AbsoluteTime[] - start, 0.01]|>,
                      <|"ok" -> False, "error" -> picture, "messages" -> {}|>]],
                True,
                  <|"ok" -> False, "error" -> "The result is a picture the app can't show: " <> plot,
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
        answer = run[code, styleOf[body]];
        log[If[answer["ok"], "  -> " <> clip[answer["text"], 120] <> Which[
            KeyExistsQ[answer, "picture"], " (picture, " <>
              ToString[Round[(StringLength[answer["picture"]["light"]] + StringLength[answer["picture"]["dark"]]) / 1024]] <> " KB)",
            KeyExistsQ[answer, "model"], " (3D model, " <> ToString[Round[Total[StringLength /@ Cases[answer["model"], _String, Infinity]] / 1024]] <> " KB)",
            True, ""],
          "  x " <> answer["error"]]];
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
While[!$stopping && AbsoluteTime[] - $lastActive < 60 $idleMinutes, Pause[0.1]; closeFinished[]];
If[!$stopping, log["No runs for ", $idleMinutes, " minutes: stopping."]];
(* Lets the answer to a stop request go out, and closes the listener before the kernel goes. *)
Pause[0.3];
Quiet[DeleteObject[listener]];
Exit[0];
