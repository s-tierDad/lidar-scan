import json
import tempfile
import unittest
from pathlib import Path

import numpy as np

from lidarpipe import load_dataset, read_conf, read_depth


class DatasetTests(unittest.TestCase):
    def test_photo_only_and_mixed_capture(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pose = np.eye(4).tolist()
            photo = {"file_path": "images/first.jpg", "transform_matrix": pose}
            second = dict(photo, file_path="images/second.jpg", depth_file_path="second.bin")
            meta = dict(w=32, h=32, fl_x=16, fl_y=16, cx=16, cy=16, frames=[photo])
            manifest = root / "transforms.json"
            manifest.write_text(json.dumps(meta))
            views, dw, dh = load_dataset(root, require_depth=False)
            self.assertEqual((len(views), dw, dh), (1, 0, 0))
            with self.assertRaises(SystemExit):
                load_dataset(root)
            meta.update(depth_w=2, depth_h=2, frames=[photo, second])
            manifest.write_text(json.dumps(meta))
            np.ones(4, dtype="<f4").tofile(root / "second.bin")
            depth_views, dw, dh = load_dataset(root)
            self.assertEqual([view.idx for view in depth_views], [1])
            np.testing.assert_array_equal(read_depth(depth_views[0], dw, dh), np.ones((2, 2)))
            np.testing.assert_array_equal(read_conf(depth_views[0], dw, dh), np.full((2, 2), 2))
            photos, _, _ = load_dataset(root, require_depth=False)
            self.assertEqual([view.image_path.name for view in photos], ["first.jpg", "second.jpg"])
            self.assertIsNone(photos[0].depth_path)
