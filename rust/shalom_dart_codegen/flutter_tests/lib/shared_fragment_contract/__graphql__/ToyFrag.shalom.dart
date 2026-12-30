// ignore_for_file: constant_identifier_names, non_constant_identifier_names, unused_import, camel_case_types, unnecessary_this, unnecessary_non_null_assertion, depend_on_referenced_packages, empty_statements, annotate_overrides, no_leading_underscores_for_local_identifiers, unnecessary_cast, camel_case_extensions
// GENERATED CODE - DO NOT MODIFY BY HAND
// Fragment: ToyFrag

import "../../graphql/__graphql__/schema.shalom.dart";
import 'package:shalom/shalom.dart' as shalom_core;
import 'package:collection/collection.dart';

import 'dart:async' show Stream;
import 'package:flutter/widgets.dart';
import 'package:shalom_flutter/shalom_flutter.dart';

// ------------ fragment widget API -------------

extension type ToyFragRef.fromInput(shalom_core.ObservedRefInput _inner) {
  static const String fragmentName = 'ToyFrag';

  static ToyFragRef fromEntityKey(String entityKey) {
    return ToyFragRef.fromInput(
      shalom_core.ObservedRefInput(
        observableId: fragmentName,
        anchor: entityKey,
      ),
    );
  }

  static ToyFragRef fromId(String id) =>
      fromEntityKey(ToyFragData.entityKey(id));

  shalom_core.ObservedRefInput get toInput => _inner;
  String get anchor => _inner.anchor;
  shalom_core.JsonObject toJson() => {
    '__shalom_observed_ref': {
      'observable_id': _inner.observableId,
      'anchor': _inner.anchor,
    },
  };
  shalom_core.ShalomJsonValue toShalomValue() => shalom_core.shalomJsonObject({
    '__shalom_observed_ref': shalom_core.shalomJsonObject({
      'observable_id': shalom_core.shalomJsonValue(_inner.observableId),
      'anchor': shalom_core.shalomJsonValue(_inner.anchor),
    }),
  });

  /// Reads the entity this ref points to through [cache], decoding it as
  /// [ToyFragData]. Returns `null` when absent or incomplete.
  Future<ToyFragData?> readFrom(shalom_core.CacheProxy cache) async {
    return await cache.readFragment<ToyFragData>(
      fragmentName: fragmentName,
      entityKey: anchor,
      decoder: ToyFragData.fromShalomValue,
      jsonDecoder: ToyFragData.fromCache,
    );
  }

  /// Deletes the entity this ref points to from [cache].
  Future<bool> deleteFrom(shalom_core.CacheProxy cache) => cache.delete(
    anchor.contains(':') ? anchor.substring(anchor.indexOf(':') + 1) : anchor,
  );

  Stream<shalom_core.GraphQLResponse<ToyFragData>> observe(
    shalom_core.ShalomRuntimeClient client,
  ) {
    return client.subscribeToFragment<ToyFragData>(
      ref: _inner,
      decoder: ToyFragData.fromShalomValue,
      jsonDecoder: ToyFragData.fromCache,
    );
  }
}

abstract class ToyFrag {
  String get id;
  String get label;

  shalom_core.JsonObject toJson();
  shalom_core.ShalomJsonValue toShalomValue();
}

final class ToyFragData implements ToyFrag, shalom_core.FragmentInterface {
  final String id;
  final String label;

  const ToyFragData({required this.id, required this.label});

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ToyFragData && id == other.id && label == other.label);

  @override
  int get hashCode => Object.hashAll([id, label]);

  @override
  String fragment$Name() => 'ToyFrag';

  @override
  String entity$Type() => 'Toy';

  @override
  String entity$Id() => this.id;

  /// The normalized cache key for the entity identified by [id], e.g.
  /// `'Toy:123'`.
  static String entityKey(String id) => 'Toy:$id';

  /// Deletes the entity identified by [id] from [cache].
  static Future<bool> deleteFrom(shalom_core.CacheProxy cache, String id) {
    return cache.delete(id);
  }

  static ToyFragData fromCache(shalom_core.JsonObject data) {
    final String id$value = data['id'] as String;
    final String label$value = data['label'] as String;
    return ToyFragData(id: id$value, label: label$value);
  }

  static ToyFragData fromShalomValue(shalom_core.ShalomJsonValue data) {
    final shalom_core.ShalomJsonValue? id$raw = data.field('id');
    final String id$value = id$raw!.stringValue;
    final shalom_core.ShalomJsonValue? label$raw = data.field('label');
    final String label$value = label$raw!.stringValue;
    return ToyFragData(id: id$value, label: label$value);
  }

  shalom_core.JsonObject toJson() {
    return {'id': this.id, 'label': this.label};
  }

  @override
  shalom_core.ShalomJsonValue toShalomValue() => shalom_core.shalomJsonObject({
    'id': shalom_core.shalomJsonValue(this.id!),

    'label': shalom_core.shalomJsonValue(this.label!),
  });
}

abstract class $ToyFrag extends StatelessWidget
    with ShalomDataBuilders<ToyFragData> {
  final ToyFragRef ref;
  const $ToyFrag({super.key, required this.ref});

  Widget buildData(BuildContext context, ToyFragData data);
  Widget buildLoading(BuildContext context) => const SizedBox.shrink();
  Widget buildError(BuildContext context, Object error) => ErrorWidget(error);

  @override
  Widget build(BuildContext context) {
    return ToyFragScope.state(ref: ref, builder: buildState);
  }
}

class ToyFragScope extends StatelessWidget {
  final ToyFragRef ref;
  final ShalomDataWidgetBuilder<ToyFragData> builder;
  final WidgetBuilder? loadingBuilder;
  final ShalomErrorBuilder? errorBuilder;
  final ShalomStateWidgetBuilder<ToyFragData>? stateBuilder;

  const ToyFragScope({
    super.key,
    required this.ref,
    required this.builder,
    this.loadingBuilder,
    this.errorBuilder,
  }) : stateBuilder = null;

  /// Builds every state with [builder]: loading, data, a failure with or
  /// without data, and what was held for the previous [ref] while the new
  /// one loads. The other three builders are then not called.
  const ToyFragScope.state({
    super.key,
    required this.ref,
    required ShalomStateWidgetBuilder<ToyFragData> builder,
  }) : stateBuilder = builder,
       builder = _unused$,
       loadingBuilder = null,
       errorBuilder = null;

  static Widget _unused$(BuildContext context, Object? data) =>
      const SizedBox.shrink();

  @override
  Widget build(BuildContext context) {
    final stateBuilder = this.stateBuilder;
    if (stateBuilder != null) {
      return ShalomDataScope<ToyFragData>.state(
        identity: ref.toInput,
        observe: (client) => ref.observe(client),
        builder: stateBuilder,
      );
    }
    return ShalomDataScope<ToyFragData>(
      identity: ref.toInput,
      observe: (client) => ref.observe(client),
      loadingBuilder: loadingBuilder,
      errorBuilder: errorBuilder,
      builder: builder,
    );
  }
}

// ------------ END fragment widget API -------------
