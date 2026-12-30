import client/network/rates.{Connected, Connecting, Reconnecting}
import client/ui/connection_status
import gleam/list
import lustre/dev/query

pub fn status_announces_label_and_styles_both_dots_test() {
  list.each(
    [
      #(Connecting, "Connecting", "status-warning"),
      #(Connected, "Connected", "status-success"),
      #(Reconnecting(1), "Reconnecting (1)", "status-error"),
      #(Reconnecting(12), "Reconnecting (12)", "status-error"),
    ],
    fn(example) {
      let #(status, label, color) = example
      let view = connection_status.indicator(status)
      assert query.matches(view, query.attribute("role", "status"))
      assert query.matches(view, query.text(label))
      let assert [first, second] =
        query.find_all(view, query.element(query.class("status")))
      assert query.matches(first, query.class(color))
      assert query.matches(second, query.class(color))
    },
  )
}
