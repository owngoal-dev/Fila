#if canImport(UIKit)
    import SnapKit
    import UIKit

    open class TabContentTableViewController: TabContentViewController, UITableViewDataSource, UITableViewDelegate {
        public let tableView: UITableView
        public var clearsSelectionOnViewWillAppear = true

        public init(style: UITableView.Style) {
            tableView = UITableView(frame: .zero, style: style)
            super.init(nibName: nil, bundle: nil)
        }

        override open func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = tableView.backgroundColor
            tableView.dataSource = self
            tableView.delegate = self
            view.addSubview(tableView)
            if #available(iOS 17.0, *) { view.keyboardLayoutGuide.usesBottomSafeArea = false }
            tableView.snp.makeConstraints { make in
                make.top.equalToSuperview()
                make.leading.trailing.equalTo(view.safeAreaLayoutGuide)
                make.bottom.equalTo(view.keyboardLayoutGuide.snp.top)
            }
        }

        override open func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            guard clearsSelectionOnViewWillAppear, let selected = tableView.indexPathForSelectedRow else { return }
            tableView.deselectRow(at: selected, animated: animated)
        }

        open func numberOfSections(in _: UITableView) -> Int { 1 }
        open func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { 0 }
        open func tableView(_: UITableView, cellForRowAt _: IndexPath) -> UITableViewCell {
            fatalError("tableView(_:cellForRowAt:) must be overridden")
        }
    }
#endif
