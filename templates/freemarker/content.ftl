<#--
Body section of the GetFeatureInfo template, it's provided with one feature collection, and
will be called multiple times if there are various feature collections
-->
<table class="featureInfo">
  <caption class="featureInfo">${type.name}</caption>
  <tr>
<#list type.attributes as attribute>
  <#if !attribute.isGeometry>
    <th >${attribute.name}</th>
  </#if>
</#list>
  </tr>

<#assign odd = false>
<#list features as feature>
  <#if odd>
    <tr class="odd">
  <#else>
    <tr>
  </#if>
  <#assign odd = !odd>

  <#list feature.attributes as attribute>
    <#if !attribute.isGeometry>
      <#if attribute.value?starts_with("http://") || attribute.value?starts_with("https://")>
      <td><a href="${attribute.value}" target="_blank">${attribute.value}</a></td>
      <#else>
      <td>${attribute.value}</td>
      </#if>
    </#if>
  </#list>
  </tr>
</#list>
</table>
<br/>