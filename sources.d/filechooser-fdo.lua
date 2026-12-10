-- File dialogs. kippbus filechooser is the FileChooser portal backend: it owns
-- org.freedesktop.impl.portal.desktop.kippbus, prints filechooser/kippbus/<ref>
-- lines itself and publishes filechooser/ask for a picker to answer, so this
-- file has no feed and no request: kipp passes through both ways.
-- bus/filechooser.odin lists the fields and requests.
source { name = "filechooser", exec = "kippbus filechooser", retains = "filechooser/kippbus/*", takes = { "filechooser/path", "filechooser/answer", "filechooser/cancel" } }
