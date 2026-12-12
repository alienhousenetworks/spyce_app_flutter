import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

/// Shared, gently damped snapping for the discovery card pagers.
class DiscoveryPageScrollPhysics extends PageScrollPhysics {
  const DiscoveryPageScrollPhysics({
    super.parent,
    this.stiffness = 300,
    this.dampingRatio = 1,
  });

  final double stiffness;
  final double dampingRatio;

  @override
  SpringDescription get spring => SpringDescription.withDampingRatio(
    mass: 0.5,
    stiffness: stiffness,
    ratio: dampingRatio,
  );

  @override
  DiscoveryPageScrollPhysics applyTo(ScrollPhysics? ancestor) {
    return DiscoveryPageScrollPhysics(
      parent: buildParent(ancestor),
      stiffness: stiffness,
      dampingRatio: dampingRatio,
    );
  }
}
