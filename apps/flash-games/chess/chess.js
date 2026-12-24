/* Pi Chess rules and computer player. Written for this project; CC0-1.0. */
(function (root) {
  "use strict";
  var START = "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1";
  var VAL = { p: 100, n: 320, b: 330, r: 500, q: 900, k: 20000 };

  function parseFen(fen) {
    var parts = fen.trim().split(/\s+/);
    var board = new Array(64).fill(null);
    var rows = parts[0].split("/");
    for (var r = 0; r < 8; r++) {
      var f = 0;
      for (var i = 0; i < rows[r].length; i++) {
        var c = rows[r][i];
        if (/\d/.test(c)) { f += parseInt(c, 10); }
        else { board[r * 8 + f] = c; f++; }
      }
    }
    return {
      board: board,
      turn: parts[1] || "w",
      castle: parts[2] === "-" ? "" : (parts[2] || ""),
      ep: (!parts[3] || parts[3] === "-") ? -1 : sqFromName(parts[3]),
      half: parseInt(parts[4] || "0", 10),
      full: parseInt(parts[5] || "1", 10)
    };
  }
  function sqName(i) { return "abcdefgh"[i & 7] + (8 - (i >> 3)); }
  function sqFromName(s) { return (8 - parseInt(s[1], 10)) * 8 + "abcdefgh".indexOf(s[0]); }
  function toFen(s) {
    var rows = [];
    for (var r = 0; r < 8; r++) {
      var row = "", e = 0;
      for (var f = 0; f < 8; f++) {
        var p = s.board[r * 8 + f];
        if (!p) { e++; } else { if (e) { row += e; e = 0; } row += p; }
      }
      if (e) row += e;
      rows.push(row);
    }
    return rows.join("/") + " " + s.turn + " " + (s.castle || "-") + " " + (s.ep < 0 ? "-" : sqName(s.ep)) + " " + s.half + " " + s.full;
  }
  function colorOf(p) { return p ? (p === p.toUpperCase() ? "w" : "b") : null; }
  function clone(s) { return { board: s.board.slice(), turn: s.turn, castle: s.castle, ep: s.ep, half: s.half, full: s.full }; }

  var KN = [[-2,-1],[-2,1],[-1,-2],[-1,2],[1,-2],[1,2],[2,-1],[2,1]];
  var KG = [[-1,-1],[-1,0],[-1,1],[0,-1],[0,1],[1,-1],[1,0],[1,1]];
  var BI = [[-1,-1],[-1,1],[1,-1],[1,1]];
  var RO = [[-1,0],[1,0],[0,-1],[0,1]];

  function onBoard(r, f) { return r >= 0 && r < 8 && f >= 0 && f < 8; }

  function attacked(s, sq, by) {
    var r = sq >> 3, f = sq & 7, i, rr, ff, p;
    // pawns
    var pr = by === "w" ? r + 1 : r - 1;
    for (i = -1; i <= 1; i += 2) {
      ff = f + i;
      if (onBoard(pr, ff)) { p = s.board[pr * 8 + ff]; if (p && colorOf(p) === by && p.toLowerCase() === "p") return true; }
    }
    for (i = 0; i < 8; i++) {
      rr = r + KN[i][0]; ff = f + KN[i][1];
      if (onBoard(rr, ff)) { p = s.board[rr * 8 + ff]; if (p && colorOf(p) === by && p.toLowerCase() === "n") return true; }
      rr = r + KG[i][0]; ff = f + KG[i][1];
      if (onBoard(rr, ff)) { p = s.board[rr * 8 + ff]; if (p && colorOf(p) === by && p.toLowerCase() === "k") return true; }
    }
    function slide(dirs, kinds) {
      for (var d = 0; d < dirs.length; d++) {
        var r2 = r + dirs[d][0], f2 = f + dirs[d][1];
        while (onBoard(r2, f2)) {
          var q = s.board[r2 * 8 + f2];
          if (q) {
            if (colorOf(q) === by && kinds.indexOf(q.toLowerCase()) >= 0) return true;
            break;
          }
          r2 += dirs[d][0]; f2 += dirs[d][1];
        }
      }
      return false;
    }
    return slide(BI, "bq") || slide(RO, "rq");
  }

  function kingSq(s, color) {
    var k = color === "w" ? "K" : "k";
    for (var i = 0; i < 64; i++) if (s.board[i] === k) return i;
    return -1;
  }
  function inCheck(s, color) {
    var k = kingSq(s, color);
    return k >= 0 && attacked(s, k, color === "w" ? "b" : "w");
  }

  function pseudoMoves(s) {
    var moves = [], us = s.turn, them = us === "w" ? "b" : "w";
    function add(from, to, extra) {
      var m = { from: from, to: to };
      if (extra) for (var k in extra) m[k] = extra[k];
      moves.push(m);
    }
    for (var i = 0; i < 64; i++) {
      var p = s.board[i];
      if (!p || colorOf(p) !== us) continue;
      var r = i >> 3, f = i & 7, t = p.toLowerCase(), d, rr, ff, j, q;
      if (t === "p") {
        var dir = us === "w" ? -1 : 1, startRow = us === "w" ? 6 : 1, promoRow = us === "w" ? 0 : 7;
        rr = r + dir;
        if (onBoard(rr, f) && !s.board[rr * 8 + f]) {
          if (rr === promoRow) { ["q","r","b","n"].forEach(function (x) { add(i, rr * 8 + f, { promo: x }); }); }
          else {
            add(i, rr * 8 + f);
            if (r === startRow && !s.board[(r + 2 * dir) * 8 + f]) add(i, (r + 2 * dir) * 8 + f, { dbl: true });
          }
        }
        for (d = -1; d <= 1; d += 2) {
          ff = f + d;
          if (!onBoard(rr, ff)) continue;
          var to = rr * 8 + ff;
          q = s.board[to];
          if (q && colorOf(q) === them) {
            if (rr === promoRow) { ["q","r","b","n"].forEach(function (x) { add(i, to, { promo: x }); }); }
            else add(i, to);
          } else if (to === s.ep) {
            add(i, to, { ep: true });
          }
        }
      } else if (t === "n" || t === "k") {
        var dirs = t === "n" ? KN : KG;
        for (j = 0; j < 8; j++) {
          rr = r + dirs[j][0]; ff = f + dirs[j][1];
          if (!onBoard(rr, ff)) continue;
          q = s.board[rr * 8 + ff];
          if (!q || colorOf(q) !== us) add(i, rr * 8 + ff);
        }
        if (t === "k") {
          var home = us === "w" ? 60 : 4;
          if (i === home && !attacked(s, home, them)) {
            var ks = us === "w" ? "K" : "k", qs = us === "w" ? "Q" : "q";
            var rook = us === "w" ? "R" : "r";
            if (s.castle.indexOf(ks) >= 0 && !s.board[home + 1] && !s.board[home + 2] && s.board[home + 3] === rook &&
                !attacked(s, home + 1, them) && !attacked(s, home + 2, them)) add(i, home + 2, { castle: "k" });
            if (s.castle.indexOf(qs) >= 0 && !s.board[home - 1] && !s.board[home - 2] && !s.board[home - 3] && s.board[home - 4] === rook &&
                !attacked(s, home - 1, them) && !attacked(s, home - 2, them)) add(i, home - 2, { castle: "q" });
          }
        }
      } else {
        var sd = t === "b" ? BI : t === "r" ? RO : KG;
        for (j = 0; j < sd.length; j++) {
          rr = r + sd[j][0]; ff = f + sd[j][1];
          while (onBoard(rr, ff)) {
            q = s.board[rr * 8 + ff];
            if (!q) add(i, rr * 8 + ff);
            else { if (colorOf(q) !== us) add(i, rr * 8 + ff); break; }
            rr += sd[j][0]; ff += sd[j][1];
          }
        }
      }
    }
    return moves;
  }

  function makeMove(s, m) {
    var n = clone(s), us = s.turn, p = n.board[m.from], t = p.toLowerCase();
    var captured = n.board[m.to];
    n.board[m.to] = p;
    n.board[m.from] = null;
    if (m.ep) { n.board[m.to + (us === "w" ? 8 : -8)] = null; captured = us === "w" ? "p" : "P"; }
    if (m.promo) n.board[m.to] = us === "w" ? m.promo.toUpperCase() : m.promo;
    if (m.castle === "k") { n.board[m.from + 1] = n.board[m.from + 3]; n.board[m.from + 3] = null; }
    if (m.castle === "q") { n.board[m.from - 1] = n.board[m.from - 4]; n.board[m.from - 4] = null; }
    // castling rights
    var c = n.castle;
    function drop(ch) { c = c.replace(ch, ""); }
    if (t === "k") { if (us === "w") { drop("K"); drop("Q"); } else { drop("k"); drop("q"); } }
    [[63, "K"], [56, "Q"], [7, "k"], [0, "q"]].forEach(function (rc) {
      if (m.from === rc[0] || m.to === rc[0]) drop(rc[1]);
    });
    n.castle = c;
    n.ep = m.dbl ? (m.from + m.to) / 2 : -1;
    n.half = (t === "p" || captured) ? 0 : n.half + 1;
    if (us === "b") n.full++;
    n.turn = us === "w" ? "b" : "w";
    m.captured = captured || null;
    return n;
  }

  function legalMoves(s) {
    var us = s.turn;
    return pseudoMoves(s).filter(function (m) {
      var n = makeMove(s, m);
      return !inCheck(n, us);
    });
  }

  function status(s) {
    var lm = legalMoves(s), check = inCheck(s, s.turn);
    if (lm.length === 0) {
      if (check) return { over: true, check: true, result: s.turn === "w" ? "Checkmate. Black wins." : "Checkmate. White wins." };
      return { over: true, check: false, result: "Stalemate. Draw." };
    }
    if (s.half >= 100) return { over: true, check: check, result: "Draw by fifty-move rule." };
    // insufficient material
    var pieces = s.board.filter(function (p) { return p; }).map(function (p) { return p.toLowerCase(); });
    if (pieces.length === 2 || (pieces.length === 3 && pieces.some(function (p) { return p === "n" || p === "b"; })))
      return { over: true, check: check, result: "Draw: not enough pieces to checkmate." };
    return { over: false, check: check, result: null };
  }

  function san(s, m, next, legal) {
    var p = s.board[m.from], t = p.toLowerCase(), out;
    if (m.castle) out = m.castle === "k" ? "O-O" : "O-O-O";
    else {
      var cap = !!s.board[m.to] || m.ep;
      out = t === "p" ? "" : t.toUpperCase();
      if (t === "p" && cap) out += "abcdefgh"[m.from & 7];
      if (t !== "p") {
        var others = legal.filter(function (o) { return o.from !== m.from && o.to === m.to && s.board[o.from] === p; });
        if (others.length) {
          var sameFile = others.some(function (o) { return (o.from & 7) === (m.from & 7); });
          var sameRank = others.some(function (o) { return (o.from >> 3) === (m.from >> 3); });
          if (!sameFile) out += "abcdefgh"[m.from & 7];
          else if (!sameRank) out += String(8 - (m.from >> 3));
          else out += sqName(m.from);
        }
      }
      if (cap) out += "x";
      out += sqName(m.to);
      if (m.promo) out += "=" + m.promo.toUpperCase();
    }
    var st = status(next);
    if (st.over && st.check) out += "#"; else if (st.check) out += "+";
    return out;
  }

  // ------------------------------------------------------------- engine
  var PST_P = [0,0,0,0,0,0,0,0, 50,50,50,50,50,50,50,50, 10,10,20,30,30,20,10,10, 5,5,10,25,25,10,5,5, 0,0,0,20,20,0,0,0, 5,-5,-10,0,0,-10,-5,5, 5,10,10,-20,-20,10,10,5, 0,0,0,0,0,0,0,0];
  var PST_N = [-50,-40,-30,-30,-30,-30,-40,-50, -40,-20,0,0,0,0,-20,-40, -30,0,10,15,15,10,0,-30, -30,5,15,20,20,15,5,-30, -30,0,15,20,20,15,0,-30, -30,5,10,15,15,10,5,-30, -40,-20,0,5,5,0,-20,-40, -50,-40,-30,-30,-30,-30,-40,-50];
  var PST_B = [-20,-10,-10,-10,-10,-10,-10,-20, -10,0,0,0,0,0,0,-10, -10,0,5,10,10,5,0,-10, -10,5,5,10,10,5,5,-10, -10,0,10,10,10,10,0,-10, -10,10,10,10,10,10,10,-10, -10,5,0,0,0,0,5,-10, -20,-10,-10,-10,-10,-10,-10,-20];
  var PST_R = [0,0,0,0,0,0,0,0, 5,10,10,10,10,10,10,5, -5,0,0,0,0,0,0,-5, -5,0,0,0,0,0,0,-5, -5,0,0,0,0,0,0,-5, -5,0,0,0,0,0,0,-5, -5,0,0,0,0,0,0,-5, 0,0,0,5,5,0,0,0];
  var PST_Q = [-20,-10,-10,-5,-5,-10,-10,-20, -10,0,0,0,0,0,0,-10, -10,0,5,5,5,5,0,-10, -5,0,5,5,5,5,0,-5, 0,0,5,5,5,5,0,-5, -10,5,5,5,5,5,0,-10, -10,0,5,0,0,0,0,-10, -20,-10,-10,-5,-5,-10,-10,-20];
  var PST_K = [-30,-40,-40,-50,-50,-40,-40,-30, -30,-40,-40,-50,-50,-40,-40,-30, -30,-40,-40,-50,-50,-40,-40,-30, -30,-40,-40,-50,-50,-40,-40,-30, -20,-30,-30,-40,-40,-30,-30,-20, -10,-20,-20,-20,-20,-20,-20,-10, 20,20,0,0,0,0,20,20, 20,30,10,0,0,10,30,20];
  var PST = { p: PST_P, n: PST_N, b: PST_B, r: PST_R, q: PST_Q, k: PST_K };

  function evaluate(s) {
    // score from White's point of view
    var score = 0;
    for (var i = 0; i < 64; i++) {
      var p = s.board[i];
      if (!p) continue;
      var t = p.toLowerCase(), white = colorOf(p) === "w";
      var idx = white ? i : (i ^ 56);
      var v = VAL[t] + PST[t][idx];
      score += white ? v : -v;
    }
    return score;
  }

  function orderMoves(s, moves) {
    moves.forEach(function (m) {
      var victim = s.board[m.to] || (m.ep ? "p" : null);
      m.score = victim ? 10 * VAL[victim.toLowerCase()] - VAL[s.board[m.from].toLowerCase()] : 0;
      if (m.promo) m.score += 800;
    });
    moves.sort(function (a, b) { return b.score - a.score; });
    return moves;
  }

  function quiesce(s, alpha, beta, ply) {
    var stand = evaluate(s) * (s.turn === "w" ? 1 : -1);
    if (ply > 6) return stand;
    if (stand >= beta) return beta;
    if (stand > alpha) alpha = stand;
    var moves = legalMoves(s).filter(function (m) { return s.board[m.to] || m.ep || m.promo; });
    orderMoves(s, moves);
    for (var i = 0; i < moves.length; i++) {
      var v = -quiesce(makeMove(s, moves[i]), -beta, -alpha, ply + 1);
      if (v >= beta) return beta;
      if (v > alpha) alpha = v;
    }
    return alpha;
  }

  function search(s, depth, alpha, beta, ply) {
    var moves = legalMoves(s);
    if (moves.length === 0) return inCheck(s, s.turn) ? -100000 + ply : 0;
    if (depth <= 0) return quiesce(s, alpha, beta, 0);
    orderMoves(s, moves);
    var best = -Infinity;
    for (var i = 0; i < moves.length; i++) {
      var v = -search(makeMove(s, moves[i]), depth - 1, -beta, -alpha, ply + 1);
      if (v > best) best = v;
      if (best > alpha) alpha = best;
      if (alpha >= beta) break;
    }
    return best;
  }

  function bestMove(s, level) {
    var depth = level === 1 ? 1 : level === 3 ? 3 : 2;
    var moves = legalMoves(s);
    if (!moves.length) return null;
    orderMoves(s, moves);
    var scored = [];
    var alpha = -Infinity;
    for (var i = 0; i < moves.length; i++) {
      var v = -search(makeMove(s, moves[i]), depth - 1, -Infinity, -alpha, 1);
      scored.push({ m: moves[i], v: v });
      if (v > alpha) alpha = v;
    }
    scored.sort(function (a, b) { return b.v - a.v; });
    if (level === 1) {
      // easy: pick randomly among reasonable moves
      var pool = scored.filter(function (x) { return x.v >= scored[0].v - 150; });
      return pool[Math.floor(Math.random() * pool.length)].m;
    }
    var top = scored.filter(function (x) { return x.v === scored[0].v; });
    return top[Math.floor(Math.random() * top.length)].m;
  }

  var api = { START: START, parseFen: parseFen, toFen: toFen, legalMoves: legalMoves, makeMove: makeMove,
              status: status, inCheck: inCheck, san: san, bestMove: bestMove, sqName: sqName,
              colorOf: colorOf, evaluate: evaluate };
  if (typeof module !== "undefined" && module.exports) module.exports = api;
  root.PiChess = api;
})(typeof window !== "undefined" ? window : globalThis);
