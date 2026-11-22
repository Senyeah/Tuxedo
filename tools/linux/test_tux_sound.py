#!/usr/bin/env -S uv run
# SPDX-License-Identifier: GPL-2.0-or-later
# /// script
# requires-python = ">=3.9"
# dependencies = []
# ///
"""Tests the pure parts of tux-sound (tux-guest 1.12.0): the device's list, what the bus must do, the sink-to-card mapping and the PipeWire
graph. The helper's loops are checked in a guest by sound-devices-check.py."""
import importlib.machinery
import importlib.util
import os
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
path = os.path.join(HERE, "tux-guest", "usr", "lib", "tux", "tux-sound")
spec = importlib.util.spec_from_loader("tux_sound", importlib.machinery.SourceFileLoader("tux_sound", path))
ts = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ts)

BODY = """dev iphone slot=8 present=1 title=iPhone
dev ipad slot=24 present=0 title=iPad
dev iphone-display slot=25 present=1 title=iPhone display
dev ipad-display slot=0 present=0 title=iPad display
default ipad
"""


def sink(i, name, cls="Audio/Sink"):
    return {"id": i, "type": "PipeWire:Interface:Node", "info": {"props": {"media.class": cls, "node.name": name}}}


def default(name):
    return {"id": 38, "type": "PipeWire:Interface:Metadata", "props": {"metadata.name": "default"},
            "metadata": [{"subject": 0, "key": "default.audio.sink", "type": "Spa:String:JSON", "value": {"name": name}}]}


class Parse(unittest.TestCase):
    def test_list_and_wish(self):
        devs, want = ts.parse(BODY)
        self.assertEqual(want, "ipad")
        self.assertEqual(devs["iphone"], {"slot": 8, "present": True, "title": "iPhone"})
        self.assertEqual(devs["iphone-display"]["title"], "iPhone display")
        self.assertFalse(devs["ipad"]["present"])
        self.assertEqual(devs["ipad-display"]["slot"], 0)

    def test_no_wish_and_junk(self):
        devs, want = ts.parse("dev ipad slot=24 present=1 title=iPad\nnonsense\ndev bad slot=x present=1 title=x\n")
        self.assertIsNone(want)
        self.assertEqual(list(devs), ["ipad"])


class Bus(unittest.TestCase):
    def test_plugged_card_that_is_missing_needs_one_rescan(self):
        devs, _ = ts.parse("dev iphone slot=8 present=1 title=a\ndev ipad slot=24 present=1 title=b\ndev iphone-display slot=25 present=1 title=c\n")
        self.assertEqual(ts.bus_actions(devs, lambda s: s == 8), [("rescan", None)])

    def test_unplugged_card_that_is_there_is_removed(self):
        devs, _ = ts.parse("dev iphone slot=8 present=1 title=a\ndev ipad slot=24 present=0 title=b\n")
        self.assertEqual(ts.bus_actions(devs, lambda s: True), [("remove", "ipad")])

    def test_nothing_to_do(self):
        devs, _ = ts.parse(BODY)
        self.assertEqual(ts.bus_actions(devs, lambda s: s in (8, 25)), [])

    def test_the_iphone_card_is_never_removed(self):
        devs, _ = ts.parse("dev iphone slot=8 present=0 title=a\n")
        self.assertEqual(ts.bus_actions(devs, lambda s: True), [])

    def test_unknown_slot_is_left_alone(self):
        devs, _ = ts.parse("dev ipad-display slot=0 present=1 title=a\n")
        self.assertEqual(ts.bus_actions(devs, lambda s: False), [])

    def test_pci_path(self):
        self.assertEqual(ts.pci_path(24), "/sys/bus/pci/devices/0000:00:18.0")
        self.assertEqual(ts.pci_path(26), "/sys/bus/pci/devices/0000:00:1a.0")


class Graph(unittest.TestCase):
    def setUp(self):
        self.devs, _ = ts.parse(BODY)
        self.g = ts.Graph()

    def test_sink_names_map_to_cards_by_slot(self):
        self.assertEqual(ts.sink_dev("alsa_output.platform-3f000000.pcie-pci-0000_00_08.0.stereo-fallback", self.devs), "iphone")
        self.assertEqual(ts.sink_dev("alsa_output.platform-3f000000.pcie-pci-0000_00_18.0.stereo-fallback", self.devs), "ipad")
        self.assertIsNone(ts.sink_dev("alsa_output.pci-0000_00_1f.3.analog-stereo", self.devs))
        self.assertIsNone(ts.sink_dev(None, self.devs))

    def test_report_lists_our_sinks_and_the_default(self):
        self.g.update(sink(46, "alsa_output.x-pci-0000_00_08.0.stereo-fallback"))
        self.g.update(sink(47, "alsa_output.x-pci-0000_00_19.0.stereo-fallback"))
        self.g.update(sink(48, "alsa_output.pci-0000_00_1f.3.analog-stereo"))
        self.g.update(default("alsa_output.x-pci-0000_00_19.0.stereo-fallback"))
        self.assertEqual(self.g.report(self.devs), "sink iphone\nsink iphone-display\ndefault iphone-display\n")

    def test_default_that_is_not_ours_is_none(self):
        self.g.update(sink(46, "alsa_output.x-pci-0000_00_08.0.stereo-fallback"))
        self.g.update(default("alsa_output.pci-0000_00_1f.3.analog-stereo"))
        self.assertEqual(self.g.report(self.devs), "sink iphone\ndefault none\n")

    def test_removed_and_non_sink_objects(self):
        self.g.update(sink(46, "alsa_output.x-pci-0000_00_08.0.stereo-fallback"))
        self.g.update(sink(47, "alsa_input.x-pci-0000_00_18.0.stereo-fallback", "Audio/Source"))
        self.assertEqual(self.g.report(self.devs), "sink iphone\ndefault none\n")
        self.g.update({"id": 46, "info": None})
        self.assertEqual(self.g.report(self.devs), "default none\n")

    def test_node_by_card(self):
        self.g.update(sink(46, "alsa_output.x-pci-0000_00_08.0.stereo-fallback"))
        self.assertEqual(self.g.name_of("iphone", self.devs), "alsa_output.x-pci-0000_00_08.0.stereo-fallback")
        self.assertIsNone(self.g.name_of("ipad", self.devs))

    def test_metadata_without_default_clears_it(self):
        self.g.update(default("alsa_output.x-pci-0000_00_08.0.stereo-fallback"))
        self.g.update({"id": 38, "type": "PipeWire:Interface:Metadata", "props": {"metadata.name": "default"}, "metadata": []})
        self.assertIsNone(self.g.default)


class Session(unittest.TestCase):
    def test_wish_is_applied_once_the_sink_exists_and_not_again(self):
        calls = []
        ts.set_default = lambda name: calls.append(name) or True
        s = ts.Session()
        s.devs, s.want = ts.parse(BODY)
        s.graph.update(sink(46, "alsa_output.x-pci-0000_00_08.0.stereo-fallback"))
        s.graph.update(default("alsa_output.x-pci-0000_00_08.0.stereo-fallback"))
        text = s.step()
        self.assertEqual(calls, [])  # no iPad sink yet: the wish waits
        self.assertEqual(text, "sink iphone\ndefault iphone\n")
        s.graph.update(sink(47, "alsa_output.x-pci-0000_00_18.0.stereo-fallback"))
        s.step()
        self.assertEqual(calls, ["alsa_output.x-pci-0000_00_18.0.stereo-fallback"])
        s.graph.update(default("alsa_output.x-pci-0000_00_08.0.stereo-fallback"))  # the user picks the iPhone in Plasma
        s.step()
        self.assertEqual(len(calls), 1)  # the wish was met once: it is not forced again

    def test_report_is_sent_only_when_it_changes(self):
        s = ts.Session()
        s.devs, s.want = ts.parse(BODY.replace("default ipad\n", ""))
        s.graph.update(sink(46, "alsa_output.x-pci-0000_00_08.0.stereo-fallback"))
        self.assertIsNotNone(s.step())
        self.assertIsNone(s.step())
        s.graph.update(sink(47, "alsa_output.x-pci-0000_00_19.0.stereo-fallback"))
        self.assertIn("sink iphone-display", s.step())

    def test_nothing_is_reported_before_the_device_list_is_known(self):
        s = ts.Session()
        s.graph.update(sink(46, "alsa_output.x-pci-0000_00_08.0.stereo-fallback"))
        self.assertIsNone(s.step())


if __name__ == "__main__":
    unittest.main(verbosity=2)
