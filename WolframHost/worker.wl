(* Disposable per-request Wolfram Language worker for Manicule's Wolfram host.
   Started by server.py in a macOS sandbox (sandbox.sb) with a scrubbed environment (no token, no network address),
   reads one request JSON from MANICULE_WOLFRAM_REQ, runs the code in an isolated context with forbidden contexts
   and host symbols blocked, writes the result JSON to MANICULE_WOLFRAM_RES, and exits. *)

Begin["ManiculeHost`"];

$reqPath = Environment["MANICULE_WOLFRAM_REQ"];
$resPath = Environment["MANICULE_WOLFRAM_RES"];
$timeLimit = Replace[Quiet@ToExpression[Environment["MANICULE_WOLFRAM_TIME_LIMIT"]], Except[_Integer?Positive] -> 30];
$memoryLimit = Replace[Quiet@ToExpression[Environment["MANICULE_WOLFRAM_MEMORY_LIMIT"]], Except[_Integer?Positive] -> 2*^9];

Quiet[SetEnvironment[{"MANICULE_WOLFRAM_REQ" -> None, "MANICULE_WOLFRAM_RES" -> None,
  "MANICULE_WOLFRAM_TIME_LIMIT" -> None, "MANICULE_WOLFRAM_MEMORY_LIMIT" -> None}]];

If[!StringQ[$reqPath] || $reqPath === "" || !StringQ[$resPath] || $resPath === "",
  Print["MANICULE_WOLFRAM_REQ and MANICULE_WOLFRAM_RES must be set."]; Exit[1]];

(* Functions that reach outside the kernel, inspect/mutate contexts or symbol tables, or build code from strings past this check. *)
$blocked = {"Run", "RunProcess", "StartProcess", "KillProcess", "Import", "ImportString", "ImportByteArray", "Get", "Needs",
  "Read", "ReadList", "ReadLine", "ReadString", "ReadByteArray", "OpenRead", "OpenWrite", "OpenAppend", "Put", "PutAppend",
  "Export", "Save", "DumpSave", "DeleteFile", "DeleteDirectory", "CreateDirectory", "CreateFile", "CopyFile",
  "RenameFile", "SetDirectory", "FileNames", "URLRead", "URLExecute", "URLFetch", "URLSubmit", "URLDownload", "URLSave",
  "SystemOpen", "Install", "LinkLaunch", "LinkCreate", "LinkConnect", "ExternalEvaluate", "StartExternalSession",
  "SocketConnect", "SocketListen", "SocketOpen", "SendMail", "Quit", "Exit", "ToExpression", "Symbol", "MakeExpression",
  "Uncompress", "BinaryDeserialize", "BinaryWrite", "WriteString", "Write", "CloudDeploy", "CloudEvaluate", "CloudPut",
  "CloudGet", "Environment", "SetEnvironment", "Names", "Definition", "LibraryFunctionLoad", "Interpreter", "Databin",
  "ServiceConnect", "ServiceExecute", "ResourceFunction", "ResourceObject", "LocalSubmit", "ParallelEvaluate",
  "LaunchKernels", "RemoteEvaluate", "SystemCredential", "Encrypt", "Decrypt",
  "$ScriptCommandLine", "$CommandLine", "$Context", "$ContextPath", "Context", "Contexts",
  "Begin", "BeginPackage", "End", "EndPackage", "Unprotect", "Protect", "SetAttributes", "Attributes",
  "OwnValues", "DownValues", "UpValues", "SubValues", "FormatValues", "DefaultValues", "NValues",
  "ClearAll", "Remove"};

symbolNames[held_] := DeleteDuplicates @ Cases[held, s_Symbol :> SymbolName[Unevaluated[s]], {0, Infinity}, Heads -> True];

forbiddenContexts[held_, allowed_String] := DeleteDuplicates @ Cases[
  held,
  s_Symbol /; !MemberQ[{"System`", allowed}, Context[Unevaluated[s]]] :>
    Context[Unevaluated[s]] <> SymbolName[Unevaluated[s]],
  {0, Infinity}, Heads -> True];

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

$colour = _RGBColor | _Hue | _GrayLevel | _CMYKColor | _LABColor | _XYZColor | _LCHColor | _LUVColor;
$maxPoints = 40000;

rounded[points_, {{x0_, x1_}, {y0_, y1_}}] := With[{
    dx = 10^(Floor[Log10[Max[x1 - x0, 10^-12]]] - 5), dy = 10^(Floor[Log10[Max[y1 - y0, 10^-12]]] - 5)},
  N @ Flatten[{Round[#[[1]], dx], Round[#[[2]], dy]} & /@ points]];

plotData[result_] := Module[{g = result /. Legended[shown_, ___] :> shown, primitives, range, groups, curves, aspect},
  Which[
    Head[g] === Graphics3D, Return[$model],
    !FreeQ[g, _Graphics3D], Return["It holds 3D plots inside something else (a row, grid or list); the app shows one 3D plot at a time, so return just one."],
    Head[g] =!= Graphics, Return[$picture]];
  primitives = Normal[First[g]] /. Annotation[shown_, ___] :> shown;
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

$picture = "picture";
$rasterSide = 1000;
$meshFaces = 200;

faces[g_] := Total @ Cases[Normal[First[g]], Polygon[p_, ___] :> If[ArrayDepth[p] === 3 || (ListQ[p] && ListQ[First[p, None]] && ListQ[First[First[p, None], None]]), Length[p], 1], Infinity];
$maxPicture = 6*^6;

hexColour[h_String] := With[{digits = StringDelete[h, "#"]},
  If[StringMatchQ[digits, Repeated[HexadecimalCharacter, {6}]], RGBColor @@ (IntegerDigits[FromDigits[digits, 16], 256, 3] / 255.), None]];

styleOf[body_] := Module[{style = If[AssociationQ[body], Lookup[body, "style", <||>], <||>], ink, palette},
  style = If[AssociationQ[style], style, <||>];
  ink = hexColour /@ Select[Replace[Lookup[style, "ink", {}], Except[_List] -> {}], StringQ];
  If[!MatchQ[ink, {_RGBColor, _RGBColor}], ink = {Black, White}];
  palette = Select[Cases[Replace[Lookup[style, "palette", {}], Except[_List] -> {}], {l_String, d_String} :> {hexColour[l], hexColour[d]}],
    FreeQ[#, None] &];
  <|"ink" -> ink, "palette" -> palette|>];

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

located[state_, p_] := If[ListQ[state["points"]] && ArrayQ[p, _, IntegerQ], state["points"][[p]], N[p]];

runsOf[state_, p_] := If[ListQ[state["points"]],
  If[ArrayQ[p, 1, IntegerQ], {p}, Select[p, ArrayQ[#, 1, IntegerQ] &]],
  If[MatrixQ[p, NumericQ], {N[p]}, N /@ Select[p, MatrixQ[#, NumericQ] &]]];
pathsOf[state_, p_] := With[{runs = runsOf[state, p]},
  Select[If[ListQ[state["points"]], state["points"][[#]] & /@ runs, runs], MatrixQ[#, NumericQ] && Length[First[#]] == 3 &]];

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
      With[{polygons = Select[Join @@ (runsOf[#[[1]], #[[2]]] & /@ group), Length[First[#, {}]] == 3 &]},
        points = Join @@ polygons;
        triangles = fan[MapThread[Range[#1, #1 + #2 - 1] &, {Most[Prepend[Accumulate[Length /@ polygons], 0]], Length /@ polygons}]];
        normals = {}; colours = {}]];
    If[triangles === {}, Nothing,
      <|"colour" -> Replace[state["colour"], None -> $wolframGold], "dark" -> Replace[darkTwin[state["colour"], palette], None -> $wolframGold],
        "opacity" -> state["opacity"], "count" -> Length[triangles], "points" -> floats[points], "normals" -> floats[normals],
        "colours" -> bytes[colours], "triangles" -> indices[triangles]|>]]] /@ groups];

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

run[code_String, style_: <|"ink" -> {Black, White}, "palette" -> {}|>, assumptions_List: {}] := Module[{context = "ManiculeRun" <> ToString[$ModuleNumber] <> "`", held, rawAssumps, badAssump, heldAssumps, bad, badCtx, data, result, answer, start},
  answer = Block[{$Context = context, $ContextPath = {"System`", context}, $MessagePrePrint = InputForm},
    held = If[SyntaxQ[code], Quiet[ToExpression[code, InputForm, Hold]], $Failed];
    rawAssumps = Select[assumptions, StringQ[#] && StringTrim[#] =!= "" &];
    badAssump = SelectFirst[rawAssumps, !SyntaxQ[#] &, None];
    heldAssumps = If[badAssump === None, Quiet[ToExpression[#, InputForm, Hold] & /@ rawAssumps], {}];
    Which[
      held === $Failed,
        <|"ok" -> False, "error" -> parseError[code], "messages" -> {}|>,
      badAssump =!= None || MemberQ[heldAssumps, $Failed],
        <|"ok" -> False, "error" -> "An assumption doesn't parse as Wolfram Language: " <> clip[ToString[If[badAssump =!= None, badAssump, ""]], 120], "messages" -> {}|>,
      (bad = Intersection[DeleteDuplicates@Join[symbolNames[held], Flatten[symbolNames /@ heldAssumps]], $blocked]) =!= {},
        <|"ok" -> False, "error" -> "Not allowed on this host: " <> StringRiffle[bad, ", "] <>
          ". Only computation runs here: no files, processes or network.", "messages" -> {}|>,
      (badCtx = DeleteDuplicates@Join[forbiddenContexts[held, context], Flatten[forbiddenContexts[#, context] & /@ heldAssumps]]) =!= {},
        <|"ok" -> False, "error" -> "Not allowed on this host: " <> StringRiffle[badCtx, ", "] <>
          ". Only computation runs here: host and external contexts are forbidden.", "messages" -> {}|>,
      True,
        start = AbsoluteTime[];
        data = EvaluationData[TimeConstrained[MemoryConstrained[
          If[heldAssumps === {},
            ReleaseHold[held],
            With[{assumpExpr = With[{list = ReleaseHold /@ heldAssumps}, If[Length[list] == 1, First[list], And @@ list]]},
              Block[{$Assumptions = assumpExpr}, Assuming[assumpExpr, ReleaseHold[held]]]]],
          $memoryLimit, $memoryOut], $timeLimit, $timeOut]];
        result = data["Result"];
        Which[
          result === $timeOut,
            <|"ok" -> False, "error" -> "It ran past " <> ToString[$timeLimit] <> " seconds and was stopped.",
              "messages" -> (clip[StringTrim@StringReplace[#, Whitespace -> " "], 500] & /@ data["MessagesText"])|>,
          result === $memoryOut,
            <|"ok" -> False, "error" -> "It needed more than 2 GB of memory and was stopped.", "messages" -> {}|>,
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
            With[{cond = If[Head[result] === ConditionalExpression && Length[result] >= 2,
                <|"label" -> clip[ToString[TeXForm[result[[2]]]], 500], "wolfram" -> clip[ToString[result[[2]], InputForm], 500]|>,
                Missing[]]},
              Join[
                <|"ok" -> True,
                  "tex" -> If[result === Null, "", clip[texOf[result], 20000]],
                  "text" -> If[result === Null, "", clip[ToString[result, InputForm], 4000]],
                  "messages" -> (clip[StringTrim@StringReplace[#, Whitespace -> " "], 500] & /@ data["MessagesText"]),
                  "seconds" -> Round[AbsoluteTime[] - start, 0.01]|>,
                If[AssociationQ[cond], <|"condition" -> cond|>, <||>]]]]
    ]
  ];
  Quiet[Remove[context <> "*"]];
  answer
];

executeRequest[] := Module[{raw, body, code, rawAssumps, answer, outBytes, stream},
  raw = Quiet @ Check[Import[$reqPath, "RawJSON"], $Failed];
  body = If[AssociationQ[raw], raw, <||>];
  code = Lookup[body, "code", Missing[]];
  rawAssumps = Replace[Lookup[body, "assumptions", {}], Except[_List] -> {}];
  answer = If[!StringQ[code] || StringTrim[code] === "",
    <|"ok" -> False, "error" -> "Send JSON with the code in \"code\".", "messages" -> {}|>,
    run[code, styleOf[body], rawAssumps]];
  outBytes = ExportByteArray[answer, "RawJSON", "Compact" -> True];
  stream = OpenWrite[$resPath, BinaryFormat -> True];
  BinaryWrite[stream, outBytes];
  Close[stream];
];

End[];

(* Lock and protect host definitions before evaluating any submitted code. *)
Quiet[Scan[ToExpression[#, InputForm, Function[sym, SetAttributes[sym, {Protected, Locked}], HoldAll]] &, Names["ManiculeHost`*"]]];
ManiculeHost`executeRequest[];
Exit[0];
