// ignore_for_file: constant_identifier_names, non_constant_identifier_names, unused_import, camel_case_types, unnecessary_this, unnecessary_non_null_assertion, depend_on_referenced_packages, empty_statements, annotate_overrides, no_leading_underscores_for_local_identifiers, unnecessary_cast, camel_case_extensions
// GENERATED CODE - DO NOT MODIFY BY HAND
// Fragment: PetWidget

import "../../graphql/__graphql__/schema.shalom.dart";
import 'package:shalom/shalom.dart' as shalom_core;
import 'package:collection/collection.dart';

import 'dart:async' show Stream;
import 'package:flutter/widgets.dart';
import 'package:shalom_flutter/shalom_flutter.dart';

// ------------ fragment widget API -------------

extension type PetWidgetRef.fromInput(shalom_core.ObservedRefInput _inner) {
  static const String fragmentName = 'PetWidget';

  static PetWidgetRef fromEntityKey(String entityKey) {
    return PetWidgetRef.fromInput(
      shalom_core.ObservedRefInput(
        observableId: fragmentName,
        anchor: entityKey,
      ),
    );
  }

  static PetWidgetRef fromId(String id) =>
      fromEntityKey(PetWidgetData.entityKey(id));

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
  /// [PetWidgetData]. Returns `null` when absent or incomplete.
  Future<PetWidgetData?> readFrom(shalom_core.CacheProxy cache) async {
    return await cache.readFragment<PetWidgetData>(
      fragmentName: fragmentName,
      entityKey: anchor,
      decoder: PetWidgetData.fromShalomValue,
      jsonDecoder: PetWidgetData.fromCache,
    );
  }

  /// Deletes the entity this ref points to from [cache].
  Future<bool> deleteFrom(shalom_core.CacheProxy cache) => cache.delete(
    anchor.contains(':') ? anchor.substring(anchor.indexOf(':') + 1) : anchor,
  );

  Stream<shalom_core.GraphQLResponse<PetWidgetData>> observe(
    shalom_core.ShalomRuntimeClient client,
  ) {
    return client.subscribeToFragment<PetWidgetData>(
      ref: _inner,
      decoder: PetWidgetData.fromShalomValue,
      jsonDecoder: PetWidgetData.fromCache,
    );
  }
}

abstract class PetWidget {
  String get id;
  String get name;

  shalom_core.JsonObject toJson();
  shalom_core.ShalomJsonValue toShalomValue();
}

final class PetWidgetData implements PetWidget, shalom_core.FragmentInterface {
  final String id;
  final String name;

  const PetWidgetData({required this.id, required this.name});

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is PetWidgetData && id == other.id && name == other.name);

  @override
  int get hashCode => Object.hashAll([id, name]);

  @override
  String fragment$Name() => 'PetWidget';

  @override
  String entity$Type() => 'Pet';

  @override
  String entity$Id() => this.id;

  /// The normalized cache key for the entity identified by [id], e.g.
  /// `'Pet:123'`.
  static String entityKey(String id) => 'Pet:$id';

  /// Deletes the entity identified by [id] from [cache].
  static Future<bool> deleteFrom(shalom_core.CacheProxy cache, String id) {
    return cache.delete(id);
  }

  static PetWidgetData fromCache(shalom_core.JsonObject data) {
    final String id$value = data['id'] as String;
    final String name$value = data['name'] as String;
    return PetWidgetData(id: id$value, name: name$value);
  }

  static PetWidgetData fromShalomValue(shalom_core.ShalomJsonValue data) {
    final shalom_core.ShalomJsonValue? id$raw = data.field('id');
    final String id$value = id$raw!.stringValue;
    final shalom_core.ShalomJsonValue? name$raw = data.field('name');
    final String name$value = name$raw!.stringValue;
    return PetWidgetData(id: id$value, name: name$value);
  }

  shalom_core.JsonObject toJson() {
    return {'id': this.id, 'name': this.name};
  }

  @override
  shalom_core.ShalomJsonValue toShalomValue() => shalom_core.shalomJsonObject({
    'id': shalom_core.shalomJsonValue(this.id!),

    'name': shalom_core.shalomJsonValue(this.name!),
  });
}

abstract class $PetWidget extends StatelessWidget
    with ShalomDataBuilders<PetWidgetData> {
  final PetWidgetRef ref;
  const $PetWidget({super.key, required this.ref});

  Widget buildData(BuildContext context, PetWidgetData data);
  Widget buildLoading(BuildContext context) => const SizedBox.shrink();
  Widget buildError(BuildContext context, Object error) => ErrorWidget(error);

  @override
  Widget build(BuildContext context) {
    return PetWidgetScope.state(ref: ref, builder: buildState);
  }
}

class PetWidgetScope extends StatelessWidget {
  final PetWidgetRef ref;
  final ShalomDataWidgetBuilder<PetWidgetData> builder;
  final WidgetBuilder? loadingBuilder;
  final ShalomErrorBuilder? errorBuilder;
  final ShalomStateWidgetBuilder<PetWidgetData>? stateBuilder;

  const PetWidgetScope({
    super.key,
    required this.ref,
    required this.builder,
    this.loadingBuilder,
    this.errorBuilder,
  }) : stateBuilder = null;

  /// Builds every state with [builder]: loading, data, a failure with or
  /// without data, and what was held for the previous [ref] while the new
  /// one loads. The other three builders are then not called.
  const PetWidgetScope.state({
    super.key,
    required this.ref,
    required ShalomStateWidgetBuilder<PetWidgetData> builder,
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
      return ShalomDataScope<PetWidgetData>.state(
        identity: ref.toInput,
        observe: (client) => ref.observe(client),
        builder: stateBuilder,
      );
    }
    return ShalomDataScope<PetWidgetData>(
      identity: ref.toInput,
      observe: (client) => ref.observe(client),
      loadingBuilder: loadingBuilder,
      errorBuilder: errorBuilder,
      builder: builder,
    );
  }
}

// ------------ END fragment widget API -------------
