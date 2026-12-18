(function () {
  "use strict";

  function typing(event) {
    var target = event.target;
    return (
      event.ctrlKey || event.metaKey || event.altKey ||
      target.isContentEditable || /^(TEXTAREA|SELECT)$/.test(target.tagName) ||
      (target.tagName === "INPUT" && target.type !== "checkbox")
    );
  }

  // Index: sorting by file, line and branch percentage, and filtering.
  function index(table) {
    var body = table.tBodies[0];
    var rows = Array.prototype.slice.call(body.rows);
    var filter = document.getElementById("filter");
    var count = document.getElementById("count");
    var total = rows.length;
    // Each row's text to filter on, kept on the row as sorting moves it.
    rows.forEach(function (row) {
      row._text = row.cells[0].textContent.toLowerCase();
    });
    var keys = {
      file: function (row) { return row.getAttribute("data-file"); },
      lines: function (row) { return parseFloat(row.getAttribute("data-lines")); },
      branches: function (row) {
        var value = row.getAttribute("data-branches");
        return value === null ? -1 : parseFloat(value);
      }
    };

    function sort(th, direction) {
      var key = keys[th.getAttribute("data-sort")];
      var sign = direction === "ascending" ? 1 : -1;
      var file = keys.file;

      rows.sort(function (a, b) {
        var x = key(a);
        var y = key(b);
        if (x < y) return -sign;
        if (x > y) return sign;
        return file(a) < file(b) ? -1 : file(a) > file(b) ? 1 : 0;
      });

      var fragment = document.createDocumentFragment();
      rows.forEach(function (row) { fragment.appendChild(row); });
      body.appendChild(fragment);

      table.querySelectorAll("th[data-sort]").forEach(function (other) {
        if (other === th) other.setAttribute("aria-sort", direction);
        else other.removeAttribute("aria-sort");
      });
    }

    table.querySelectorAll("th[data-sort]").forEach(function (th) {
      var button = document.createElement("button");
      button.type = "button";
      while (th.firstChild) button.appendChild(th.firstChild);
      th.appendChild(button);
      button.addEventListener("click", function () {
        var current = th.getAttribute("aria-sort");
        var direction = current ? (current === "ascending" ? "descending" : "ascending") : "ascending";
        sort(th, direction);
      });
    });

    function apply() {
      var words = filter.value.toLowerCase().split(/\s+/).filter(Boolean);
      var shown = 0;
      rows.forEach(function (row) {
        var match = words.every(function (word) { return row._text.indexOf(word) !== -1; });
        row.hidden = !match;
        if (match) shown++;
      });
      count.textContent = shown === total ? total + " files" : shown + " of " + total + " files";
      document.getElementById("empty").hidden = shown !== 0;
    }

    filter.hidden = false;
    filter.addEventListener("input", apply);
    filter.addEventListener("keydown", function (event) {
      if (event.key === "Escape") {
        filter.value = "";
        apply();
        filter.blur();
      }
    });
    document.addEventListener("keydown", function (event) {
      if (event.key === "/" && !typing(event)) {
        event.preventDefault();
        filter.focus();
        filter.select();
      }
    });
    apply();
  }

  // Module page: jumping between runs of uncovered and partly covered
  // lines, and opening every line's branches.
  function module() {
    var nav = document.getElementById("nav");
    var position = nav.querySelector(".pos");
    var prev = nav.querySelector("[data-nav=prev]");
    var next = nav.querySelector("[data-nav=next]");
    var expand = document.getElementById("expand");
    var stops = [];
    var current = -1;

    document.querySelectorAll(".src table").forEach(function (table) {
      var missed = false;
      table.querySelectorAll("tr.hit, tr.miss, tr.part").forEach(function (row) {
        var miss = row.className !== "hit";
        if (miss && !missed) stops.push(row);
        missed = miss;
      });
    });

    function toolbarBottom() {
      return document.querySelector(".toolbar").getBoundingClientRect().bottom;
    }

    function show(i) {
      current = i;
      position.textContent = (i + 1) + " of " + stops.length;
      location.replace("#" + stops[i].id);
    }

    function step(direction) {
      if (!stops.length) return;
      var reference;
      var row = current >= 0 && stops[current];
      var top = row && row.getBoundingClientRect().top;

      if (row && top >= toolbarBottom() && top <= window.innerHeight) {
        reference = top;
      } else {
        reference = direction > 0 ? toolbarBottom() : window.innerHeight;
      }

      var i;
      if (direction > 0) {
        for (i = 0; i < stops.length; i++) {
          if (stops[i].getBoundingClientRect().top > reference + 1) break;
        }
        if (i === stops.length) i = 0;
      } else {
        for (i = stops.length - 1; i >= 0; i--) {
          if (stops[i].getBoundingClientRect().top < reference - 1) break;
        }
        if (i < 0) i = stops.length - 1;
      }
      show(i);
    }

    if (stops.length) {
      position.textContent = stops.length + (stops.length === 1 ? " uncovered block" : " uncovered blocks");
      prev.addEventListener("click", function () { step(-1); });
      next.addEventListener("click", function () { step(1); });
      document.addEventListener("keydown", function (event) {
        if (typing(event)) return;
        if (event.key === "n") step(1);
        else if (event.key === "p") step(-1);
      });
    } else {
      position.textContent = "No uncovered lines";
      prev.disabled = true;
      next.disabled = true;
    }
    nav.hidden = false;

    if (expand) {
      var boxes = document.querySelectorAll(".br input");
      expand.hidden = false;
      expand.addEventListener("click", function () {
        var open = Array.prototype.some.call(boxes, function (box) { return !box.checked; });
        boxes.forEach(function (box) { box.checked = open; });
        expand.textContent = open ? "Collapse branches" : "Expand branches";
      });
    }
  }

  var files = document.querySelector("table.files");
  if (files) index(files);
  if (document.getElementById("nav")) module();
})();
